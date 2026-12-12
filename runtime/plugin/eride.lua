-- Eride restore support for the egon fork (see FORK.md in the repository
-- root). Lives here (not in vim/_core/defaults.lua) so that `-u NONE` and
-- `--noplugin` skip it, like runtime/plugin/autoread.lua.

if vim.g.loaded_eride_restore ~= nil then
  return
end
vim.g.loaded_eride_restore = 1

require('vim._eride').setup()
