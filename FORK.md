# egon-r Neovim distribution

Independently maintained fork of [neovim/neovim](https://github.com/neovim/neovim), kept so the editor can be customised (eride integration, restore support) without waiting on upstream. Compatibility with upstream is not guaranteed. Do not open PRs or issues upstream from this repository's changes without checking them against upstream `master` first.

- `origin`: `git@github.com:egon-r/neovim.git`
- `upstream`: `https://github.com/neovim/neovim.git`
- `main` is the fork branch. It is based on the latest **stable** upstream release tag (initially `v0.13.0`), not on upstream `master`.

## Changes on top of upstream

Authoritative list: `git log v0.13.0..main` / `git diff <upstream-tag>..HEAD`.

- **Downstream version suffix.** `NVIM_VERSION_DOWNSTREAM` in `CMakeLists.txt` is appended to the displayed version (`nvim --version` prints `NVIM v0.13.0-egon.1`). It is deliberately not `NVIM_VERSION_PRERELEASE`: that flag makes `vim.version()` report `-dev`, which would sort below `0.13.0` and break plugin version checks.
- **Build script.** `scripts/build-egon.sh`, see below.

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
