# egon-r Neovim distribution

Independently maintained fork of [neovim/neovim](https://github.com/neovim/neovim), kept so the editor can be customised (eride integration, restore support) without waiting on upstream. Compatibility with upstream is not guaranteed. Do not open PRs or issues upstream from this repository's changes without checking them against upstream `master` first.

- `origin`: `git@github.com:egon-r/neovim.git`
- `upstream`: `https://github.com/neovim/neovim.git`
- `main` is the fork branch. It is based on the latest **stable** upstream release tag (initially `v0.13.0`), not on upstream `master`.

## Changes on top of upstream

Authoritative list: `git log v0.13.0..main` / `git diff <upstream-tag>..HEAD`.

- **Downstream version suffix.** `NVIM_VERSION_DOWNSTREAM` in `CMakeLists.txt` is appended to the displayed version (`nvim --version` prints `NVIM v0.13.0-egon.2`). It is deliberately not `NVIM_VERSION_PRERELEASE`: that flag makes `vim.version()` report `-dev`, which would sort below `0.13.0` and break plugin version checks.
- **Build script.** `scripts/build-egon.sh`, see below.
- **Eride restore support.** See "Eride restore support" below.

## Eride restore support

eride (`~/Projects/eride`) restores terminal panes by letting apps declare how to
relaunch them: the app prints `ESC ] 7771 ; restore ; <base64 JSON> ESC \` and
eride stores the latest payload per pane in its state file, then types the
command (shell-quoted, after `cd <cwd>`) into a fresh shell on restore.
`runtime/lua/vim/_eride.lua` implements the Nvim side, wired from
`runtime/plugin/eride.lua` (skipped by `-u NONE`/`--noplugin`, like
`runtime/plugin/autoread.lua`). It is completely inert unless Nvim is started
with `ERIDE_RESTORE=1`; eride sets that, plus `ERIDE_PANE=<pane id>`, in every
terminal pane.

What it does:

- Writes `stdpath('state')/eride-restore/<ERIDE_PANE|cwd-hash>.vim` with
  `:mksession!` — debounced 2 s (matching eride's own state-save debounce)
  after BufEnter/BufWritePost/WinEnter/TabEnter/VimResized/VimEnter, and
  immediately on FocusLost and VimLeavePre.
- After every successful session write, emits the restore OSC with
  `argv = {vim.v.progpath, "-S", <session file>}` and `cwd` = global working
  directory, through `vim.api.nvim_ui_send()` — the only supported path that
  reaches the TUI host terminal (`io.stdout:write` does not; the editor and
  the TUI are separate processes). Payloads over the 8 KiB cap eride parses
  are skipped. Recording (session writes) is active whenever `ERIDE_RESTORE=1`,
  headless included; only the OSC announce needs an attached TUI
  (`stdout_tty` UI option).
- On a clean quit (`VimLeave` with `v:dying == 0`) emits the empty payload
  (`ESC ] 7771 ; restore ; ESC \`) — "nothing to restore". Crashes and
  signals (`v:dying > 0`, e.g. SIGHUP when eride closes the pane) emit nothing
  extra, so eride keeps the last announce and can restore the editor.

Options, and what is deliberately not touched:

- `'sessionoptions'`: narrowed to `buffers,curdir,folds,help,tabpages,winsize`
  (terminal off — restarting Nvim must not resurrect `:terminal` jobs) only if
  the user still runs the default value, and only around each `:mksession`
  call; the global option is never left changed. A user-set value is used
  as-is (one containing `terminal` will restore terminal windows).
- `'undofile'`: enabled buffer-locally for listed file buffers
  (`BufAdd`/`BufNewFile`/`BufReadPost`); the global option is never touched.
- `'swapfile'` and `'shada'`: untouched. Nvim's shada defaults already persist
  what the feature needs; swap files are what makes unsaved text recoverable.

What survives a restore (`nvim -S <session file>` in the fresh shell): saved
buffer text, undo history (undo files; for modified buffers a `:wundo!` is
forced on leave as best effort), cursor positions, folds, help windows,
window/tab layout and sizes, and the working directory. Unsaved changes
survive only if the swap file still exists — the restored session re-opens the
file and Nvim then offers `:recover` (`nvim -S` does not recover silently).
A `SIGKILL`ed instance writes nothing extra; the last debounced snapshot
stands.

Tests: `test/functional/lua/eride_spec.lua`, run with
`TEST_FILE=test/functional/lua/eride_spec.lua make functionaltest-lua`.

## Versions

Version scheme: `<upstream-version>-egon.<revision>`, initially `0.13.0-egon.1`. Increment the revision (edit `NVIM_VERSION_DOWNSTREAM` in `CMakeLists.txt`) for each changed build. When integrating a newer upstream release, change nothing but the merged upstream and reset to `egon.1`.

## Build and install

Requirements on Arch: `sudo pacman -S base-devel cmake ninja curl git gettext unzip`. Bundled dependencies (LuaJIT, libuv, tree-sitter, ...) are downloaded and built by the first build.

```sh
scripts/build-egon.sh          # RelWithDebInfo build, installs to ~/.local/nvim-egon
~/.local/nvim-egon/bin/nvim --version
```

Equivalent explicit commands:

```sh
make CMAKE_BUILD_TYPE=RelWithDebInfo CMAKE_INSTALL_PREFIX=$HOME/.local/nvim-egon
make CMAKE_INSTALL_PREFIX=$HOME/.local/nvim-egon install
```

The install never touches `/usr` or `PATH`; run the fork as `~/.local/nvim-egon/bin/nvim`. After changing the prefix or build type, `rm -rf build` first. After a release merge that changes bundled dependency versions, also `rm -rf .deps`.

## Syncing upstream

Merge upstream release tags (stable `vX.Y.Z`), not `master`:

```sh
git fetch upstream --tags
git checkout -b update/upstream-vX.Y.Z main
git merge vX.Y.Z -m "Merge upstream vX.Y.Z into the fork"
# resolve conflicts, set NVIM_VERSION_DOWNSTREAM to "egon.1", build, smoke-test
git commit -am "Prepare downstream X.Y.Z-egon.1 after upstream merge"
git checkout main && git merge --ff-only update/upstream-vX.Y.Z
git push origin main update/upstream-vX.Y.Z
```

Keep `origin` pointed at `egon-r/neovim` and `upstream` at `neovim/neovim`. The inherited GitHub Actions workflows belong to upstream's infrastructure and are disabled in this repository's settings; keep them disabled.
