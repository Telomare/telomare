#!/bin/sh
# Run from the repository root. Patch only the compiler in the temporary directory.
set -eu
dir=experiments/layer-laws
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
sh experiments/fix-foundation/baseline.sh "$out"
cp "$dir"/*.input "$dir"/*.surface experiments/base-functors/Schemes.surface "$out/"
run_study() {
  ghc --make -v0 -O0 -XGHC2021 -Wno-x-partial -i"$out/src" -i"$dir" \
    -iexperiments/fix-foundation -iexperiments/base-functors \
    -outputdir "$out/obj" "$dir/LawStudy.hs" -o "$out/study"
  "$out/study" "$out" "$1" "$out"/test/cases/bad_*.surface "$out"/test/cases/ok_*.surface
}
run_study baseline
for part in experiments/fix-foundation/primitive experiments/fix-foundation/erase \
            experiments/associated-layers/layers experiments/associated-layers/access \
            experiments/associated-layers/bundle; do
  patch -s -d "$out" -p1 --fuzz=0 < "$part.patch"
done
run_study unchecked
patch -s -d "$out" -p1 --fuzz=0 < "$dir/verify.patch"
run_study checked
diff -u "$out/baseline.txt" "$out/unchecked.txt"
diff -u "$out/baseline.txt" "$out/checked.txt"
diff -u "$out/unchecked.steps" "$out/checked.steps"
