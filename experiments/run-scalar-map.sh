#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
  -isrc -iarena -outputdir "$out" -v0 experiments/ScalarMapStudy.hs -o "$out/run"
"$out/run"
