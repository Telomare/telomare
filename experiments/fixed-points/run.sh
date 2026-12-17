#!/bin/sh
# From the repository root, compile only in a temporary directory.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
study=experiments/fixed-points
sh experiments/fix-foundation/baseline.sh "$out"
run_study() {
  ghc --make -O0 -v0 -XGHC2021 -Wno-x-partial -i"$out/src" \
    -outputdir "$out/obj" "$study/Study.hs" -o "$out/study"
  "$out/study" "$@"
}
run_study
patch -s -d "$out" -p1 --fuzz=0 < experiments/recursive-data/descent.patch
run_study descent
