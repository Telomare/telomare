#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -iarena -itest/arena -iexperiments -outputdir "$out" -rtsopts -main-is BoundaryStudy \
    experiments/BoundaryStudy.hs experiments/PredictionPerformance.hs -o "$out/check" -v0
if [ "$#" -eq 0 ]; then
  "$out/check" +RTS -K64k
else
  "$out/check" "$@"
fi
