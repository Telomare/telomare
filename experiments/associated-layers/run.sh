#!/bin/sh
# From the repository root. Only temporary copies receive the patches.
set -eu
dir=experiments/associated-layers
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
sh experiments/fix-foundation/baseline.sh "$out"
cp "$dir"/*.surface "$dir"/*.input experiments/base-functors/Schemes.surface "$out/"
run_study() {
  ghc --make -O0 -v0 -Wno-x-partial -XGHC2021 -i"$out/src" \
    -iexperiments/fix-foundation -iexperiments/base-functors \
    -outputdir "$out/obj" "$dir/LayerStudy.hs" -o "$out/study"
  "$out/study" "$out" "$1" "$out"/test/cases/bad_*.surface "$out"/test/cases/ok_*.surface
}
run_study baseline
for part in experiments/fix-foundation/primitive experiments/fix-foundation/erase; do
  patch -s -d "$out" -p1 --fuzz=0 < "$part.patch"
done
for stage in layers access bundle; do
  patch -s -d "$out" -p1 --fuzz=0 < "$dir/$stage.patch"
  run_study "$stage"
  diff -u "$out/baseline.txt" "$out/$stage.txt"
done
