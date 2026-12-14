#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -iarena -itest/arena -iexperiments -outputdir "$out" -rtsopts -main-is PredictionStudy \
    experiments/PredictionStudy.hs experiments/PredictionPerformance.hs -o "$out/check" -v0
"$out/check" "$@" +RTS -T
