# egon-r Neovim distribution

Independently maintained fork of [neovim/neovim](https://github.com/neovim/neovim), kept so the editor can be customised (eride integration, restore support) without waiting on upstream. Compatibility with upstream is not guaranteed. Do not open PRs or issues upstream from this repository's changes without checking them against upstream `master` first.

- `origin`: `git@github.com:egon-r/neovim.git`
- `upstream`: `https://github.com/neovim/neovim.git`
- `main` is the fork branch. It is based on the latest **stable** upstream release tag (initially `v0.13.0`), not on upstream `master`.

## Changes on top of upstream

Authoritative list: `git log v0.13.0..main` / `git diff <upstream-tag>..HEAD`.

- **Downstream version suffix.** `NVIM_VERSION_DOWNSTREAM` in `CMakeLists.txt` is appended to the displayed version (`nvim --version` prints `NVIM v0.13.0-egon.3`). It is deliberately not `NVIM_VERSION_PRERELEASE`: that flag makes `vim.version()` report `-dev`, which would sort below `0.13.0` and break plugin version checks.
- **Build script.** `scripts/build-egon.sh`, see below.
- **Eride restore support.** See "Eride restore support" below.
- **Release workflow.** `.github/workflows/downstream.yml`, see "Releases" below.

## Eride restore support

eride (`~/Projects/eride`) restores terminal windows by letting apps declare how to
relaunch them: the app prints `ESC ] 7771 ; restore ; <base64 JSON> ESC \` and
eride stores the latest payload per window in its state file, then types the
command (shell-quoted, after `cd <cwd>`) into a fresh shell on restore.
`runtime/lua/vim/_eride.lua` implements the Nvim side, wired from
`runtime/plugin/eride.lua` (skipped by `-u NONE`/`--noplugin`, like
`runtime/plugin/autoread.lua`). It is completely inert unless Nvim is started
with `ERIDE_RESTORE=1`; eride sets that, plus `ERIDE_WINDOW=<window id>`, in every
terminal window.

What it does:

- Writes `stdpath('state')/eride-restore/<ERIDE_WINDOW|cwd-hash>.vim` with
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
  signals (`v:dying > 0`, e.g. SIGHUP when eride closes the window) emit nothing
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

### Buffer fidelity block

`:mksession` alone loses information the editor had at write time: hidden
buffers keep only their cursor line (`badd +line`, no column), no buffer-local
marks, and the alternate buffer is only approximated by the order of the
per-window `balt` lines. So after every `:mksession` the module appends a
small block to the session file (`lua <<` heredoc, guarded by `pcall` so any
Nvim can source the file; outside this fork it is a no-op). The block embeds a
JSON snapshot — captured before the write — of every listed file buffer:

- the exact view (`winsaveview`: cursor line/column, topline, horizontal
  scroll, curswant) of its window for buffers displayed at write time;
- every buffer-local mark (`getmarklist`), with `'"` replaced by the live view
  position for displayed buffers (the stored `'"` is stale there) and the
  window's shared `''` context mark dropped;
- the global alternate buffer (by absolute path, `bufnr('#'`).

On load (`vim._eride._restore_state`) it first fixes the alternate buffer
(switch to it and back, before anything else so it cannot consume the
handlers below), then for each recorded buffer: displayed buffers get their
exact view back (`winrestview`, clamped to the loaded file); hidden buffers
stay unloaded — as plain `:mksession` leaves them, keeping restore cheap —
and get a one-shot `BufWinEnter` handler that applies marks plus the recorded
view, or the `'"` cursor (line and column) when no view exists. Entering such
a buffer therefore lands on the exact last position, and normal `BufReadPost`
processing (filetype detection, LSP attach) runs as usual. Global marks A–Z
are left to shada, which persists them; folds of hidden buffers and jumplists
are not recorded. Deleted files and special buffers (nvim-tree, quickfix,
terminals — anything with a non-empty `buftype`) are skipped; sessions
regenerated every 2 s replace the block instead of stacking it.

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

Keep `origin` pointed at `egon-r/neovim` and `upstream` at `neovim/neovim`.

## Releases

Releases are cut by tagging; `.github/workflows/downstream.yml` ("egon-r downstream") does the rest. The inherited upstream workflows are disabled individually (`disabled_manually` in repository settings) — belt and braces, since even enabled they could not fire here: their `push`/`pull_request` triggers watch `master`, which does not exist in this repository, and `release.yml`'s tag glob `v[0-9]+.[0-9]+.[0-9]+` never matches a push (upstream cuts releases by manual dispatch). A `v*-egon.*` tag triggers only the downstream workflow. Keep it that way: do not add a `master` branch and do not tag plain `vX.Y.Z` here.

- **Triggers:** pushes to `main`, PRs to `main`, tag pushes matching `v*-egon.*`, manual dispatch. Skipped entirely on private repositories (`github.event.repository.private == false`) — hosted runners are free only for public repos.
- **Build job** (ubuntu-22.04, so binaries keep a glibc 2.35 baseline; 90 min budget): full checkout so `git describe` build info is embedded, `.github/scripts/install_deps.sh`, RelWithDebInfo build installed to a temp prefix (never `$HOME`) so the package is prefix-independent, then the eride functional spec (`TEST_FILE=test/functional/lua/eride_spec.lua make functionaltest-lua`), packaging and smoke tests:
  - tarball `dist/nvim-linux-x64.tar.gz` plus `SHA256SUMS`;
  - checksum verify, extract, **move** the extracted tree, and run `bin/nvim --version` plus a VIMRUNTIME existence check under `env -i` with isolated `HOME`/XDG dirs and a bare `PATH` — relocatability from a path the tree never saw. The VIMRUNTIME check runs `nvim -l <script>`: an erroring script exits non-zero, unlike a `+lua` assert during startup, which does not change the exit code.
  - On a tag, the tag must equal `v` + the version assembled from `NVIM_VERSION_{MAJOR,MINOR,PATCH,PRERELEASE,DOWNSTREAM}` in `CMakeLists.txt` (the job fails otherwise).
- **Release job** (tags only, after build): publishes the GitHub release from the artifact. `contents: write` is granted on that job only; the `GITHUB_TOKEN` is short-lived and never persisted into the checkout.

### Asset contract

`nvim-linux-x64.tar.gz` — the asset name mirrors upstream's official Linux artifact so tooling expecting upstream naming keeps working:

- A relocatable install tree at the tarball's top level: `bin/nvim`, `lib/nvim/**` (treesitter parsers), `share/nvim/runtime/**`, plus `share/man`, `share/icons`, `share/applications`.
- Extract anywhere and run `bin/nvim`; the runtime is resolved relative to the executable, nothing is baked to an absolute prefix.
- Linux x64, RelWithDebInfo, glibc >= 2.35 (ubuntu-22.04 build).
- `SHA256SUMS` covers the tarball.

### Release process

1. Bump `NVIM_VERSION_DOWNSTREAM` in `CMakeLists.txt` (e.g. `egon.3`), commit on `main`.
2. Local check: `scripts/build-egon.sh`, then `~/.local/nvim-egon/bin/nvim --version` must print `NVIM v<version>`.
3. Push `main`, then tag and push: `git tag -a v0.13.0-egon.3 -m "Neovim 0.13.0-egon.3" && git push origin v0.13.0-egon.3`. The workflow builds, tests, verifies tag == version, and publishes the release; watch with `gh run watch --exit-status`.
4. Install with mise (release-based):

   ```sh
   mise install github:egon-r/neovim@0.13.0-egon.3
   ```

   mise's `github:` backend resolves GitHub releases (version = tag minus the leading `v`) and fetches the `nvim-linux-x64.tar.gz` asset, installing `bin/nvim` with `share/nvim/runtime` beside it. If the fresh release is hidden behind mise's `minimum_release_age` supply-chain delay, either wait it out or set `MISE_MINIMUM_RELEASE_AGE=0` for the install.
