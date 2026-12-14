#!/bin/sh
# Run from the repository root using the production analysis and generator.
set -eu
out=$(mktemp -d)
ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -outputdir "$out" experiments/DigitsGroups.hs -o "$out/check" -v0
"$out/check"
