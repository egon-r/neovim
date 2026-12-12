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

  --- Environment for a Nvim running in an eride pane.
  --- @param extra? table<string,string>
  --- @return table<string,string>
  local function eride_env(extra)
    return vim.tbl_extend('force', {
      XDG_STATE_HOME = state,
      ERIDE_RESTORE = '1',
      ERIDE_PANE = 'p1',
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

  it('installs with ERIDE_RESTORE=1 and names the file after the pane', function()
    clear({ env = eride_env() })
    eq(true, exec_lua([[return require('vim._eride').setup()]]))
    -- Installing twice must not duplicate anything.
    eq(true, exec_lua([[return require('vim._eride').setup()]]))
    local path = exec_lua([[return require('vim._eride').write_session()]])
    matches('eride%-restore/pane%-p1%.vim$', path)
    eq(true, exec_lua([[return vim.uv.fs_stat(...) ~= nil]], path))
  end)

  it('falls back to a cwd hash when ERIDE_PANE is unusable', function()
    clear({ env = eride_env({ ERIDE_PANE = 'bad/../name' }) })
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
end)
