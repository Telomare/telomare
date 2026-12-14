#!/bin/sh
# Run from the repository root in the GHC environment.
set -eu
out=$(mktemp -d)
ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -outputdir "$out" experiments/NumeralScans.hs -o "$out/check" -v0
"$out/check"
