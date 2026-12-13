-- Tests for vim._eride: eride restore support (fork-only, see FORK.md).

local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local clear = n.clear
local command = n.command
local exec_lua = n.exec_lua
local mkdir_p = n.mkdir_p
local rmdir = n.rmdir
local eq = t.eq
local matches = t.matches

describe('vim._eride', function()
  --- @type string
  local state

  before_each(function()
    state = t.tmpname(false)
    mkdir_p(state)
  end)

  after_each(function()
    rmdir(state)
  end)

  --- Environment for a Nvim running in an eride window.
  --- @param extra? table<string,string>
  --- @return table<string,string>
  local function eride_env(extra)
    return vim.tbl_extend('force', {
      XDG_STATE_HOME = state,
      ERIDE_RESTORE = '1',
      ERIDE_WINDOW = 'p1',
    }, extra or {})
  end

  it('is inert without ERIDE_RESTORE', function()
    clear({ env = { XDG_STATE_HOME = state } })
    eq(false, exec_lua([[return require('vim._eride').setup()]]))
    command('edit ' .. t.tmpname())
    eq(
      false,
      exec_lua(
        [[return vim.uv.fs_stat(vim.fs.joinpath(vim.fn.stdpath('state'), 'eride-restore')) ~= nil]]
      )
    )
    eq(
      0,
      exec_lua([[
        local ok, res = pcall(vim.api.nvim_get_autocmds, { group = 'nvim.eride_restore' })
        return ok and #res or 0
      ]])
    )
  end)

  it('treats only ERIDE_RESTORE=1 as active', function()
    clear({ env = eride_env({ ERIDE_RESTORE = '0' }) })
    eq(false, exec_lua([[return require('vim._eride').setup()]]))
  end)

  it('installs with ERIDE_RESTORE=1 and names the file after the window', function()
    clear({ env = eride_env() })
    eq(true, exec_lua([[return require('vim._eride').setup()]]))
    -- Installing twice must not duplicate anything.
    eq(true, exec_lua([[return require('vim._eride').setup()]]))
    local path = exec_lua([[return require('vim._eride').write_session()]])
    matches('eride%-restore/pane%-p1%.vim$', path)
    eq(true, exec_lua([[return vim.uv.fs_stat(...) ~= nil]], path))
  end)

  it('falls back to a cwd hash when ERIDE_WINDOW is unusable', function()
    clear({ env = eride_env({ ERIDE_WINDOW = 'bad/../name' }) })
    exec_lua([[return require('vim._eride').setup()]])
    local path = exec_lua([[return require('vim._eride').write_session()]])
    matches('eride%-restore/cwd%-[%x]+%.vim$', path)
  end)

  it('writes a session that a fresh Nvim can load', function()
    clear({ env = eride_env() })
    exec_lua([[return require('vim._eride').setup()]])
    local f1 = t.tmpname()
    local f2 = t.tmpname()
    command('edit ' .. f1)
    command('vsplit')
    command('edit ' .. f2)
    local path = exec_lua([[return require('vim._eride').write_session()]])

    clear({ args = { '-S', path } })
    eq(2, exec_lua([[return #vim.api.nvim_list_wins()]]))
    eq(f2, exec_lua([[return vim.api.nvim_buf_get_name(0)]]))
    eq(
      1,
      exec_lua([[
        local name = ...
        return #vim.tbl_filter(function(b)
          return vim.api.nvim_buf_get_name(b) == name
        end, vim.api.nvim_list_bufs())
      ]], f1)
    )
  end)

  it('encodes the restore OSC payload', function()
    clear()
    local osc = exec_lua([[
      return require('vim._eride').build_osc({ '/bin/nvim', '-S', '/s.vim' }, '/w')
    ]])
    matches('^\27%]7771;restore;[A-Za-z0-9+/]+=*\27\\$', osc)
    local decoded = exec_lua([[
      local b64 = string.match(..., '\27%]7771;restore;(.+)\27\\$')
      return vim.json.decode(vim.base64.decode(b64))
    ]], osc)
    eq({ argv = { '/bin/nvim', '-S', '/s.vim' }, cwd = '/w' }, decoded)
  end)

  it('writes the announce only through a TTY', function()
    clear({ env = eride_env() })
    exec_lua([[
      local M = require('vim._eride')
      M.setup()
      M._sent = {}
      M._send_osc = function(bytes)
        table.insert(M._sent, bytes)
      end
    ]])
    -- Headless: no UI to write to, nothing sent.
    eq(false, exec_lua([[return require('vim._eride').emit('')]]))
    eq(0, exec_lua([[return #require('vim._eride')._sent]]))
    -- Pretend the built-in TUI is attached: the clean-quit clear payload goes out verbatim.
    exec_lua([[require('vim._eride')._tty_attached = function() return true end]])
    eq(true, exec_lua([[return require('vim._eride').emit('')]]))
    eq({ '\27]7771;restore;\27\\' }, exec_lua([[return require('vim._eride')._sent]]))
    -- A session write announces the relaunch command for the new instance.
    local path = exec_lua([[return require('vim._eride').write_session()]])
    local sent = exec_lua([[return require('vim._eride')._sent]])
    eq(2, #sent)
    local decoded = exec_lua([[
      local b64 = string.match(..., '\27%]7771;restore;(.+)\27\\$')
      return vim.json.decode(vim.base64.decode(b64))
    ]], sent[2])
    eq({ exec_lua([[return vim.v.progpath]]), '-S', path }, decoded.argv)
    eq(exec_lua([[return vim.fn.getcwd(-1, -1)]]), decoded.cwd)
  end)

  it('skips announces over the 8 KiB eride cap', function()
    clear({ env = eride_env() })
    exec_lua([[
      local M = require('vim._eride')
      M.setup()
      M._tty_attached = function() return true end
      M._sent = {}
      M._send_osc = function(bytes)
        table.insert(M._sent, bytes)
      end
    ]])
    eq(
      false,
      exec_lua([[
        local M = require('vim._eride')
        return M.emit(M.encode({ string.rep('a', 9000) }, '/w'))
      ]])
    )
    eq(0, exec_lua([[return #require('vim._eride')._sent]]))
  end)

  it("enables undo files for file buffers only, buffer-locally", function()
    clear({ env = eride_env() })
    exec_lua([[return require('vim._eride').setup()]])
    command('edit ' .. t.tmpname())
    eq(true, exec_lua([[return vim.bo.undofile]]))
    eq(false, exec_lua([[return vim.go.undofile]]))
    -- Unlisted/non-file buffers stay untouched.
    exec_lua([[
      local b = vim.api.nvim_create_buf(false, false)
      vim.bo[b].buftype = 'nofile'
      vim.api.nvim_set_current_buf(b)
    ]])
    eq(false, exec_lua([[return vim.bo.undofile]]))
  end)

  it("narrows the default 'sessionoptions' only around writes", function()
    clear({ env = eride_env() })
    exec_lua([[return require('vim._eride').setup()]])
    local ssop_default = exec_lua([[return vim.go.sessionoptions]])
    exec_lua([[return require('vim._eride').write_session()]])
    eq(ssop_default, exec_lua([[return vim.go.sessionoptions]]))
    -- A user-set value is never touched.
    exec_lua([[vim.go.sessionoptions = 'buffers,terminal']])
    exec_lua([[return require('vim._eride').write_session()]])
    eq('buffers,terminal', exec_lua([[return vim.go.sessionoptions]]))
  end)

  --- Write `name` under the per-test state dir with 60 numbered lines.
  --- @param name string
  --- @return string
  local function big_file(name)
    local path = vim.fs.joinpath(state, name .. '.lua')
    local lines = {}
    for i = 1, 60 do
      lines[i] = ('-- %s line %d'):format(name, i)
    end
    local fd = io.open(path, 'w')
    fd:write(table.concat(lines, '\n') .. '\n')
    fd:close()
    return path
  end

  it('restores cursor, topline, marks, and alternate across a round trip', function()
    clear({ env = eride_env() })
    exec_lua([[return require('vim._eride').setup()]])
    local f1, f2, f3, f4 = big_file('one'), big_file('two'), big_file('three'), big_file('four')
    -- Two windows: f1 left (cursor 12,5 / topline 8), f2 right (20,8 / 15).
    -- f3 and f4 stay hidden, positioned via the |'"| mark (as a real visit
    -- would leave them), plus named marks.
    local path = exec_lua(function(paths)
      local api = vim.api
      vim.cmd.edit(paths[1])
      local w1 = api.nvim_get_current_win()
      vim.cmd.vsplit(paths[2])
      local w2 = api.nvim_get_current_win()
      -- f3 and f4 exist as listed buffers without windows (like buffers
      -- reached through a jump earlier in the session). Passing through f4
      -- makes it the alternate buffer; the window then goes back to f2.
      local b3 = vim.fn.bufadd(paths[3])
      vim.bo[b3].buflisted = true
      local b4 = vim.fn.bufadd(paths[4])
      vim.bo[b4].buflisted = true
      vim.cmd('silent! buffer ' .. b4)
      vim.cmd('silent! buffer ' .. vim.fn.bufnr(paths[2]))
      -- Positioning last: buffers are final now. Exact views in both
      -- windows; f1 cursor 12,5 / topline 8, f2 cursor 20,8 / topline 15.
      for _, spec in ipairs({
        { win = w1, topline = 8, cursor = { 12, 5 } },
        { win = w2, topline = 15, cursor = { 20, 8 } },
      }) do
        api.nvim_win_set_cursor(spec.win, { spec.topline, 0 })
        api.nvim_win_call(spec.win, function()
          vim.cmd.normal({ args = { 'zt' }, bang = true })
        end)
        api.nvim_win_set_cursor(spec.win, spec.cursor)
      end
      -- The |'"| mark is "cursor when the buffer was last left": setting it
      -- now stands in for having visited f3/f4 and positioned them.
      api.nvim_buf_set_mark(b3, '"', 25, 6, {})
      api.nvim_buf_set_mark(b3, 'c', 9, 1, {})
      api.nvim_buf_set_mark(b4, '"', 3, 2, {})
      api.nvim_buf_set_mark(b4, 'd', 30, 7, {})
      api.nvim_buf_set_mark(vim.fn.bufnr(paths[1]), 'a', 5, 2, {})
      return require('vim._eride').write_session()
    end, { f1, f2, f3, f4 })

    -- Restore from the snapshot as written. (The writer instance rewrites
    -- the file once more on exit, with whatever state the exit path leaves;
    -- this test is about the fidelity block itself.)
    local restore_path = path .. '-snapshot'
    do
      local src = io.open(path, 'r')
      local dst = io.open(restore_path, 'w')
      dst:write(src:read('*a'))
      dst:close()
      src:close()
    end

    -- Restore in a fresh instance without the eride environment: the session
    -- (and its fidelity block) must stand on its own.
    clear({ args = { '-S', restore_path } })

    -- All buffers listed, in creation order (what bufferline shows).
    eq(
      { f1, f2, f3, f4 },
      exec_lua([[
        return vim.tbl_map(function(b)
          return vim.api.nvim_buf_get_name(b)
        end, vim.tbl_filter(function(b)
          return vim.bo[b].buflisted
        end, vim.api.nvim_list_bufs()))
      ]])
    )
    eq(f2, exec_lua([[return vim.api.nvim_buf_get_name(0)]])) -- window focused at write
    eq(f4, exec_lua([[return vim.fn.bufname('#')]]))

    -- Displayed buffers: exact view (line, column, and topline), not just
    -- the cursor line that :mksession restores.
    local function view_of(fname)
      return exec_lua([[
        local fname = ...
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)) == fname then
            local view
            vim.api.nvim_win_call(win, function()
              view = vim.fn.winsaveview()
            end)
            return { lnum = view.lnum, col = view.col, topline = view.topline }
          end
        end
      ]], fname)
    end
    eq({ lnum = 12, col = 5, topline = 8 }, view_of(f1))
    eq({ lnum = 20, col = 8, topline = 15 }, view_of(f2))

    -- Marks survive, including on the displayed buffers.
    eq({ 5, 2 }, exec_lua([[return vim.api.nvim_buf_get_mark(vim.fn.bufnr(...), 'a')]], f1))

    -- Hidden buffers: entering them lands on the exact recorded cursor
    -- (column included), and their marks and filetype are in place.
    local entered = exec_lua([[
      local out = {}
      for _, fname in ipairs({ ... }) do
        vim.cmd('silent! buffer ' .. vim.fn.bufnr(fname))
        local b = vim.fn.bufnr(fname)
        out[#out + 1] = {
          fname = fname,
          cursor = vim.api.nvim_win_get_cursor(0),
          topline = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].topline,
          mark_c = vim.api.nvim_buf_get_mark(b, 'c'),
          mark_d = vim.api.nvim_buf_get_mark(b, 'd'),
        }
      end
      return out
    ]], f3, f4)
    eq({ 25, 6 }, entered[1].cursor)
    -- No recorded topline for hidden buffers: the window just keeps the
    -- cursor visible.
    eq({ 9, 1 }, entered[1].mark_c)
    eq({ 3, 2 }, entered[2].cursor)
    eq({ 30, 7 }, entered[2].mark_d)
  end)

  it('keeps recording after a debounced write fired', function()
    clear({ env = eride_env() })
    exec_lua([[return require('vim._eride').setup()]])
    local f1, f2 = big_file('one'), big_file('two')
    command('edit ' .. f1)
    -- The BufEnter write is debounced 2 s; wait for it to fire. vim.defer_fn's
    -- one-shot timer closes itself around its callback, leaving a dead handle
    -- behind unless the callback clears the reference.
    eq(
      true,
      exec_lua([[
        local path = vim.fs.joinpath(vim.fn.stdpath('state'), 'eride-restore', 'pane-p1.vim')
        return vim.wait(6000, function()
          return vim.uv.fs_stat(path) ~= nil
        end)
      ]])
    )
    -- A later editor event must still schedule and land a fresh write: with
    -- the dead handle around, this BufEnter would error and the file would
    -- stay at the first write's state forever.
    command('edit ' .. f2)
    eq(
      true,
      exec_lua([[
        local path = vim.fs.joinpath(vim.fn.stdpath('state'), 'eride-restore', 'pane-p1.vim')
        local name = ...
        return vim.wait(6000, function()
          local f = io.open(path, 'r')
          if not f then
            return false
          end
          local content = f:read('*a')
          f:close()
          return content:find(name, 1, true) ~= nil
        end)
      ]], f2)
    )
  end)

  it('regenerates the fidelity block instead of stacking it', function()
    clear({ env = eride_env() })
    exec_lua([[return require('vim._eride').setup()]])
    command('edit ' .. big_file('one'))
    local path = exec_lua([[return require('vim._eride').write_session()]])
    exec_lua([[return require('vim._eride').write_session()]])
    local content = table.concat(vim.fn.readfile(path), '\n')
    local _, count = content:gsub('" vim._eride: buffer fidelity state', '')
    eq(1, count)
    -- And the regenerated file still restores cleanly.
    clear({ args = { '-S', path } })
    eq(1, exec_lua([[return #vim.api.nvim_list_wins()]]))
  end)

  it('skips special buffers and tolerates deleted files on restore', function()
    clear({ env = eride_env() })
    exec_lua([[return require('vim._eride').setup()]])
    local f1, f2 = big_file('one'), big_file('two')
    -- An unlisted nofile buffer in its own window, like nvim-tree.
    command('edit ' .. f1)
    command('vsplit')
    exec_lua([[
      local b = vim.api.nvim_create_buf(false, true)
      vim.bo[b].buftype = 'nofile'
      vim.api.nvim_buf_set_name(b, vim.fs.joinpath(..., 'tree-buffer'))
      vim.api.nvim_win_set_buf(0, b)
    ]], state)
    command('wincmd p')
    -- f2 is loaded but hidden, like a buffer only visited so far.
    command('edit ' .. f2)
    command('buffer ' .. exec_lua([[return vim.fn.bufnr(...)]] , f1))
    local captured = exec_lua([[
      return vim.tbl_map(function(e)
        return e.name
      end, require('vim._eride')._capture_state().buffers)
    ]])
    eq({ f1, f2 }, captured)
    local path = exec_lua([[return require('vim._eride').write_session()]])
    -- The file disappears between snapshot and restore (eride restarts are
    -- not instantaneous): restoring must still succeed for everything else.
    os.remove(f2)
    clear({ args = { '-S', path } })
    eq(1, exec_lua([[return #vim.api.nvim_list_wins()]]))
    eq(f1, exec_lua([[return vim.api.nvim_buf_get_name(0)]]))
    -- No junk: the special buffer is neither listed nor displayed.
    eq(
      { f1, f2 },
      exec_lua([[
        return vim.tbl_map(function(b)
          return vim.api.nvim_buf_get_name(b)
        end, vim.tbl_filter(function(b)
          return vim.bo[b].buflisted
        end, vim.api.nvim_list_bufs()))
      ]])
    )
  end)
end)
