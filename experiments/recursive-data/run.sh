#!/bin/sh
# Run from the repository root. Patch only the temporary compiler.
set -eu
study=experiments/recursive-data
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp -R src "$out/"
run_study() {
  ghc --make -O0 -v0 -XGHC2021 -Wno-x-partial -i"$out/src" \
    -outputdir "$out/obj" "$study/Study.hs" -o "$out/study"
  "$out/study" "$1" "$out/$1.txt" test/cases/bad_*.surface test/cases/ok_*.surface
}
run_study baseline
patch -s -d "$out" -p1 --fuzz=0 < "$study/descent.patch"
run_study experiment
diff -u "$out/baseline.txt" "$out/experiment.txt"
