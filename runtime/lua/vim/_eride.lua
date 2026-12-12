-- Eride (~/Projects/eride) restore support for the egon fork. Fork-only code:
-- see the "Eride restore support" section of FORK.md in the repository root.
--
-- When Nvim runs in an eride terminal pane ($ERIDE_RESTORE=1), snapshot the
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

--- Stable session file name for this pane: "$ERIDE_PANE" when it looks like
--- an identifier, else a hash of the working directory.
--- @return string
local function pane_tag()
  local pane = vim.env.ERIDE_PANE
  if pane and pane:match('^[A-Za-z0-9_.%-]+$') then
    return 'pane-' .. pane
  end
  return 'cwd-' .. vim.fn.sha256(vim.fn.getcwd(-1, -1)):sub(1, 16)
end

--- @return string
local function session_path()
  return vim.fs.joinpath(vim.fn.stdpath('state'), 'eride-restore', pane_tag() .. '.vim')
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
  pending_timer = vim.defer_fn(M.write_session, delay or WRITE_DELAY_MS)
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
        -- Clean quit: eride should keep nothing for this pane.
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
