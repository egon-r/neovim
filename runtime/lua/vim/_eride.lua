-- Eride (~/Projects/eride) restore support for the egon fork. Fork-only code:
-- see the "Eride restore support" section of FORK.md in the repository root.
--
-- When Nvim runs in an eride terminal window ($ERIDE_RESTORE=1), snapshot the
-- editor state with :mksession after editor events, and tell eride how to
-- relaunch Nvim by writing an OSC 7771 sequence to the host terminal. Every
-- entry point is gated on $ERIDE_RESTORE: without it this module is inert.

local api = vim.api

local M = {}

-- OSC 7771;restore;<base64(JSON)> ST. Mirrors eride's terminal protocol
-- (its libghostty-vt OSC handler; BEL after the payload is accepted, too).
local OSC_PREFIX = '\027]7771;restore;'
local OSC_ST = '\027\\'

-- eride caps the OSC content it parses at 8 KiB. The payload is only paths,
-- but skip the announce instead of feeding eride an over-long sequence.
local OSC_MAX_BYTES = 8192

-- Debounce for session writes triggered by editor events, matching eride's
-- own state-save debounce. FocusLost and VimLeavePre write immediately.
local WRITE_DELAY_MS = 2000

-- eride must not resurrect :terminal jobs, so "terminal" is dropped from the
-- default 'sessionoptions' for our writes.
local SSOP_DEFAULT = 'blank,buffers,curdir,folds,help,tabpages,winsize,terminal'
local SSOP_ERIDE = 'buffers,curdir,folds,help,tabpages,winsize'

local installed = false
local pending_timer --- @type uv.uv_timer_t?

--- Marker line written into the session file, so regeneration never stacks
--- duplicate fidelity blocks: mksession! overwrites the file, and the append
--- below adds exactly one block per write.
local FIDELITY_BEGIN = '" vim._eride: buffer fidelity state (v1)'

--- True when the window is a real split/frame window, not a floating or
--- external one: only those participate in session layout.
--- @param winid integer
--- @return boolean
local function is_layout_win(winid)
  local cfg = api.nvim_win_get_config(winid)
  return cfg.relative == '' and not cfg.external
end

--- The layout window currently showing `bufnr`, current tab first, else any.
--- @param bufnr integer
--- @return integer?
local function window_for(bufnr)
  local cur_tab = api.nvim_get_current_tabpage()
  local tabs = { cur_tab }
  for _, tab in ipairs(api.nvim_list_tabpages()) do
    if tab ~= cur_tab then
      tabs[#tabs + 1] = tab
    end
  end
  for _, tab in ipairs(tabs) do
    for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
      if is_layout_win(win) and api.nvim_win_get_buf(win) == bufnr then
        return win
      end
    end
  end
  return nil
end

--- Collect the state that :mksession alone does not carry: the exact view
--- (cursor line/column, topline, horizontal scroll) of every displayed file
--- buffer, every buffer-local mark (including |'"| for hidden buffers), and
--- the global alternate buffer. Tests read this via M._capture_state().
--- @return table
function M._capture_state()
  local buffers = {}
  for _, info in ipairs(vim.fn.getbufinfo({ buflisted = 1 })) do
    -- Only normal file buffers: the session itself handles help windows, and
    -- special buffers (nvim-tree, quickfix, ...) are deliberately skipped.
    if info.name ~= '' and vim.bo[info.bufnr].buftype == '' then
      local entry = { name = info.name, marks = {} }
      local win = window_for(info.bufnr)
      if win then
        local view --- @type table
        api.nvim_win_call(win, function()
          view = vim.fn.winsaveview()
        end)
        entry.view = view
      end
      for _, mark in ipairs(vim.fn.getmarklist(info.bufnr)) do
        -- pos is {bufnr, lnum, col, off}; skip marks outside any buffer.
        -- "''" is the window's last-jump context, not a per-buffer mark: it
        -- carries one shared value, so recording it would restore garbage.
        if mark.pos[2] > 0 and mark.mark ~= "''" then
          entry.marks[#entry.marks + 1] = { mark = mark.mark, pos = mark.pos }
        end
      end
      if win and entry.view then
        -- For a displayed buffer the stored |'"| is stale (it reflects when
        -- the buffer was last hidden); the live view is the truth.
        for _, m in ipairs(entry.marks) do
          if m.mark == "'\"" then
            m.pos = { info.bufnr, entry.view.lnum, (entry.view.col or 0) + 1, 0 }
            break
          end
        end
      end
      buffers[#buffers + 1] = entry
    end
  end
  local alt_nr = vim.fn.bufnr('#')
  return {
    version = 1,
    buffers = buffers,
    alternate = alt_nr > 0
      and vim.bo[alt_nr].buftype == ''
      and api.nvim_buf_get_name(alt_nr)
      or '',
  }
end

--- Serialize `state` as JSON that can be embedded in a Lua `[===[...]===[`
--- long bracket: JSON cannot contain `]===[` outside a string (a `]` is only
--- followed by `,`/`}`/`/`), and inside strings any `]===` is escaped.
--- @param state table
--- @return string
local function fidelity_json(state)
  local json = vim.json.encode(state)
  return json:gsub('%]===', '\\u005d===')
end

--- Append the fidelity block to a freshly written session file. The block is
--- plain Lua so any Nvim can source the session (it is a no-op outside this
--- fork, where `vim._eride` does not exist).
--- @param path string
--- @param state table
local function append_fidelity(path, state)
  local block = table.concat({
    FIDELITY_BEGIN,
    "lua << EOLUAERIDE",
    '-- Appended by vim._eride; restores exact cursor/topline/marks that',
    '-- :mksession does not carry. Ignored where vim._eride is unavailable.',
    "pcall(function()",
    ("  require('vim._eride')._restore_state(vim.json.decode([===[%s]===]))"):format(
      fidelity_json(state)
    ),
    "end)",
    'EOLUAERIDE',
  }, '\n')
  local fd = vim.uv.fs_open(path, 'a', tonumber('600', 8))
  if not fd then
    return
  end
  vim.uv.fs_write(fd, '\n' .. block .. '\n')
  vim.uv.fs_close(fd)
end

--- Clamp a recorded view to the loaded buffer before winrestview, which
--- errors on out-of-range lines.
--- @param view table
--- @param line_count integer
--- @return table
local function clamp_view(view, line_count)
  local v = vim.deepcopy(view)
  v.lnum = math.min(math.max(v.lnum or 1, 1), line_count)
  if v.topline then
    v.topline = math.min(math.max(v.topline, 1), line_count)
  end
  return v
end

--- Restore one buffer's exact view in `win`.
--- @param win integer
--- @param view table
local function apply_view(win, view)
  if not api.nvim_win_is_valid(win) then
    return
  end
  api.nvim_win_call(win, function()
    pcall(vim.fn.winrestview, clamp_view(view, api.nvim_buf_line_count(0)))
  end)
end

--- Set a recorded mark back. Works on unloaded buffers, so this runs eagerly
--- for every recorded buffer. getmarklist() reports (1,0)-positions as
--- {bufnr, lnum, 1-based col, off}, while nvim_buf_set_mark() takes
--- (1,0)-indexed {line, 0-based col} (|api-indexing|).
--- @param bufnr integer
--- @param marks table[]
local function apply_marks(bufnr, marks)
  for _, m in ipairs(marks or {}) do
    pcall(api.nvim_buf_set_mark, bufnr, m.mark:sub(2), m.pos[2], m.pos[3] - 1, {})
  end
end

--- Restore the fidelity state recorded by _capture_state(). Called from the
--- `lua <<` block appended to the session file, i.e. in the restored instance
--- right after the session finished loading. Displayed buffers get their
--- exact view immediately; the rest get a one-shot BufWinEnter handler so
--- entering them later lands on the recorded position.
--- @param state table?
function M._restore_state(state)
  if not state or state.version ~= 1 then
    return
  end
  local by_name = {}
  for _, b in ipairs(api.nvim_list_bufs()) do
    local name = api.nvim_buf_get_name(b)
    if name ~= '' then
      by_name[name] = b
    end
  end
  -- The alternate buffer is order-dependent in :mksession (a per-window
  -- "balt"); make the global one exact. Switching to it and back leaves '#'
  -- pointing at it; keepjumps/winsaveview keep this cheap and invisible.
  -- This must run before the per-buffer handlers below are registered: the
  -- pass-through display would otherwise consume a hidden buffer's one-shot
  -- BufWinEnter handler.
  local alt = state.alternate ~= '' and by_name[state.alternate] or nil
  local cur = api.nvim_get_current_buf()
  if alt and alt ~= cur then
    pcall(function()
      local view = vim.fn.winsaveview()
      vim.cmd('silent! keepjumps buffer ' .. alt)
      vim.cmd('keepjumps buffer ' .. cur)
      vim.fn.winrestview(view)
    end)
  end
  for _, entry in ipairs(state.buffers or {}) do
    local bufnr = by_name[entry.name]
    if bufnr then
      local wins = {}
      for _, win in ipairs(api.nvim_list_wins()) do
        if is_layout_win(win) and api.nvim_win_get_buf(win) == bufnr then
          wins[#wins + 1] = win
        end
      end
      if #wins > 0 then
        -- Displayed at load: the buffer is already loaded, apply everything
        -- now so the session settles on the recorded view immediately.
        apply_marks(bufnr, entry.marks)
        if entry.view then
          for _, win in ipairs(wins) do
            apply_view(win, entry.view)
          end
        end
      else
        -- Hidden at load: keep it unloaded (only :badd created it), so the
        -- restore stays as cheap as plain :mksession. Everything is applied
        -- the first time it is displayed. Without a recorded view (hidden at
        -- write time) the exact topline is unknowable; the |'"| mark still
        -- gives the exact cursor line/column, which `badd +line` alone does
        -- not carry.
        local quote --- @type {pos: integer[]}|nil
        for _, m in ipairs(entry.marks or {}) do
          if m.mark == "'\"" then
            quote = m
            break
          end
        end
        api.nvim_create_autocmd('BufWinEnter', {
          buffer = bufnr,
          once = true,
          nested = true,
          callback = function()
            if api.nvim_win_get_buf(0) ~= bufnr then
              return
            end
            apply_marks(bufnr, entry.marks)
            if entry.view then
              apply_view(0, entry.view)
            elseif quote then
              local lnum = math.min(quote.pos[2], api.nvim_buf_line_count(0))
              pcall(api.nvim_win_set_cursor, 0, { lnum, math.max(quote.pos[3] - 1, 0) })
            end
          end,
        })
      end
    end
  end
end

--- Stable session file name for this window: "$ERIDE_WINDOW" when it looks
--- like an identifier, else a hash of the working directory.
--- @return string
local function window_tag()
  local window = vim.env.ERIDE_WINDOW
  if window and window:match('^[A-Za-z0-9_.%-]+$') then
    return 'pane-' .. window
  end
  return 'cwd-' .. vim.fn.sha256(vim.fn.getcwd(-1, -1)):sub(1, 16)
end

--- @return string
local function session_path()
  return vim.fs.joinpath(vim.fn.stdpath('state'), 'eride-restore', window_tag() .. '.vim')
end

--- Base64 payload of the restore command: eride types `argv` into the fresh
--- shell (shell-quoted) after `cd cwd`, followed by Enter.
--- @param argv string[]
--- @param cwd string
--- @return string
function M.encode(argv, cwd)
  return vim.base64.encode(vim.json.encode({ argv = argv, cwd = cwd }))
end

--- Full OSC sequence announcing the restore command.
--- @param argv string[]
--- @param cwd string
--- @return string
function M.build_osc(argv, cwd)
  return OSC_PREFIX .. M.encode(argv, cwd) .. OSC_ST
end

--- True when a UI with the "stdout_tty" option is attached; |nvim_ui_send()|
--- writes through exactly those UIs (the built-in TUI).
--- @return boolean
function M._tty_attached()
  for _, ui in ipairs(api.nvim_list_uis()) do
    if ui.stdout_tty then
      return true
    end
  end
  return false
end

--- Raw bytes to the host terminal. Test seam.
--- @param bytes string
function M._send_osc(bytes)
  api.nvim_ui_send(bytes)
end

--- Write `b64` (already base64-encoded; '' means "nothing to restore") to the
--- host terminal when a TUI is attached. Returns whether it was sent.
--- @param b64 string
--- @return boolean
function M.emit(b64)
  local bytes = OSC_PREFIX .. b64 .. OSC_ST
  if #bytes > OSC_MAX_BYTES or not M._tty_attached() then
    return false
  end
  M._send_osc(bytes)
  return true
end

--- Undo files keep buffer history across restarts. Buffer-local, so the
--- user's global 'undofile' is never touched.
--- @param bufnr integer
local function want_undo_file(bufnr)
  local bo = vim.bo[bufnr]
  if bo.buftype == '' and bo.buflisted and not bo.undofile then
    bo.undofile = true
  end
end

--- Best effort: flush undo files of modified file buffers so the undo history
--- of unsaved changes survives a restore (see FORK.md for the honest limits).
local function save_undo_files()
  for _, b in ipairs(vim.fn.getbufinfo({ buflisted = 1, bufmodified = 1 })) do
    if vim.bo[b.bufnr].buftype == '' and b.name ~= '' then
      pcall(api.nvim_buf_call, b.bufnr, function()
        vim.cmd('silent! wundo!')
      end)
    end
  end
end

--- Write the session snapshot now; announce the restore command on success.
--- Also called directly by tests.
--- @return string? Written session file path, or nil when the write failed.
function M.write_session()
  if not installed then
    return nil
  end
  local path = session_path()
  if not pcall(vim.fn.mkdir, vim.fs.dirname(path), 'p') then
    return nil
  end
  -- Capture what :mksession does not carry, before writing (mksession does
  -- not change views, but the snapshot must describe the pre-write state).
  local state = M._capture_state()
  -- Narrow 'sessionoptions' only around the write, and only when the user
  -- still runs the default: the global value is never left changed.
  local ssop = vim.go.sessionoptions
  local narrowed = ssop == SSOP_DEFAULT
  if narrowed then
    vim.go.sessionoptions = SSOP_ERIDE
  end
  local ok, err = pcall(api.nvim_cmd, { cmd = 'mksession', bang = true, args = { path } }, {})
  if narrowed then
    vim.go.sessionoptions = ssop
  end
  if not ok then
    vim.notify(('eride-restore: mksession failed: %s'):format(err), vim.log.levels.WARN)
    return nil
  end
  append_fidelity(path, state)
  M.emit(M.encode({ vim.v.progpath, '-S', path }, vim.fn.getcwd(-1, -1)))
  return path
end

local function write_now()
  if pending_timer then
    pending_timer:close()
    pending_timer = nil
  end
  save_undo_files()
  M.write_session()
end

--- @param delay? integer
local function schedule_write(delay)
  if not installed then
    return
  end
  if pending_timer then
    pending_timer:close()
    pending_timer = nil
  end
  -- Clear the reference in the callback: vim.defer_fn's one-shot timer closes
  -- itself around its callback, so a fired handle would error on close() and
  -- abort whatever schedule_write/write_now was about to do (the write after
  -- it would never be scheduled).
  pending_timer = vim.defer_fn(function()
    pending_timer = nil
    M.write_session()
  end, delay or WRITE_DELAY_MS)
end

--- Install the autocmds. Returns false when inactive ($ERIDE_RESTORE unset).
--- Recording is then active for the editor session; the OSC announce is only
--- written when a TUI (a UI with the "stdout_tty" option) is attached, which
--- is how eride runs Nvim.
--- @return boolean
function M.setup()
  if installed then
    return true
  end
  if vim.env.ERIDE_RESTORE ~= '1' then
    return false
  end

  installed = true
  local augroup = api.nvim_create_augroup('nvim.eride_restore', { clear = true })

  for _, event in ipairs({ 'BufEnter', 'BufWritePost', 'WinEnter', 'TabEnter', 'VimResized' }) do
    api.nvim_create_autocmd(event, {
      group = augroup,
      callback = function()
        schedule_write()
      end,
    })
  end
  -- Announce shortly after startup, before any user event has happened.
  api.nvim_create_autocmd('VimEnter', {
    group = augroup,
    callback = function()
      schedule_write()
    end,
  })
  api.nvim_create_autocmd('FocusLost', {
    group = augroup,
    callback = function()
      write_now()
    end,
  })
  api.nvim_create_autocmd('VimLeavePre', {
    group = augroup,
    callback = function()
      write_now()
    end,
  })
  api.nvim_create_autocmd('VimLeave', {
    group = augroup,
    callback = function()
      if vim.v.dying == 0 then
        -- Clean quit: eride should keep nothing for this window.
        M.emit('')
      end
    end,
  })
  api.nvim_create_autocmd({ 'BufAdd', 'BufNewFile', 'BufReadPost' }, {
    group = augroup,
    callback = function(ev)
      want_undo_file(ev.buf)
    end,
  })

  return true
end

return M
