#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -hide-all-packages -package base -package containers -package mtl \
    -package directory -package filepath -package template-haskell \
    -package array -package transformers -isrc -iarena -itest/arena -outputdir "$out" \
    test/arena/Main.hs -o "$out/check" -v0
"$out/check"
