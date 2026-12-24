#!/bin/sh
# Run the ALNvim test suite.
#
#   tests/run.sh
#
# Uses -u NONE so the suite is independent of the user's config, and adds only
# the repo itself to the runtimepath — no plugin manager, no plenary, no
# network. Exits non-zero on failure.
set -e
cd -- "$(dirname -- "$0")/.."  # some specs read repo files by relative path
repo=$(pwd -W 2>/dev/null || pwd)  # Git Bash: Neovim needs C:/..., not /c/...
exec nvim --headless -u NONE \
  --cmd "set rtp+=$repo" \
  --cmd "lua package.path = package.path .. ';$repo/?.lua;$repo/?/init.lua'" \
  -l "$repo/tests/run.lua"
