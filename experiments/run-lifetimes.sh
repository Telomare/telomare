#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -iarena -itest/arena -iexperiments -outputdir "$out" -rtsopts -main-is LifetimeStudy \
    experiments/LifetimeStudy.hs experiments/PredictionPerformance.hs -o "$out/check" -v0
case "${1:-warm}" in
  warm) "$out/check" +RTS -T ;;
  heap)
    echo case,layout,slots,max_live_bytes
    for name in chain stale taken skipped early loop; do
      for layout in packed reuse edges clear; do
        "$out/check" "$name" "$layout" +RTS -T -G1 -A256k
      done
    done ;;
  *) exit 2 ;;
esac
