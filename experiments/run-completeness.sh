#!/bin/sh
# Run from the project root after building the library.
set -eu
out=$(mktemp -d)
mkdir "$out/Surface"
cp src/Surface/Prove.hs "$out/Surface/"
cp experiments/LegacyLinear.hs "$out/Surface/Linear.hs"
run_checks() {
  for probe in Completeness ObligationChecks; do
    cabal exec --offline -- runghc -XGHC2021 -Wno-x-partial -i"$out" -isrc -iexperiments "experiments/$probe.hs"
  done
}
echo "Original arithmetic solver"
run_checks
patch -s -d "$out" -p1 < experiments/completeness.patch
echo "Bounded prototype"
run_checks
echo "Production solver"
cp src/Surface/Linear.hs "$out/Surface/Linear.hs"
run_checks
