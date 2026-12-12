#!/bin/sh
# Build and install the egon-r Neovim fork into ~/.local/nvim-egon.
# Never touches /usr, ~/.local/bin or PATH. Override the prefix with NVIM_EGON_PREFIX.
set -eu
cd "$(dirname "$0")/.."
PREFIX="${NVIM_EGON_PREFIX:-$HOME/.local/nvim-egon}"
make CMAKE_BUILD_TYPE=RelWithDebInfo CMAKE_INSTALL_PREFIX="$PREFIX"
make CMAKE_INSTALL_PREFIX="$PREFIX" install
"$PREFIX/bin/nvim" --version | head -3
