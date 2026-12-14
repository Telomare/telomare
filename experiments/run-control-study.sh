#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -iarena -itest/arena -iexperiments -outputdir "$out" -rtsopts -main-is ControlStudy \
    experiments/ControlStudy.hs experiments/PredictionPerformance.hs -o "$out/check" -v0
"$out/check" long +RTS -K64k
"$out/check" "$@" +RTS -T
