#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cabal build --offline lib:newlang >&2
cabal exec --offline -- ghc -O1 -Wall -Werror -rtsopts -package newlang -outputdir "$out" experiments/PredictionPerformance.hs -o "$out/check" -v0 >&2
case "${1:-warm}" in
warm) "$out/check" +RTS -T ;;
heap)
  echo case,model,n,mode,max_live_bytes
  for workload in ignore-list:65536 ignore-num:65536 reverse:256 sum:128 gcd:12 fib:11; do
    for model in reference digits; do
      for mode in execute predict; do
        "$out/check" "${workload%:*}" "$model" "${workload#*:}" "$mode" +RTS -T -G1 -A256k
      done
    done
  done ;;
*) exit 2 ;;
esac
