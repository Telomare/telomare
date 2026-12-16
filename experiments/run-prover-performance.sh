#!/bin/sh
# Run after cabal build --offline lib:newlang. Only patch temporary copies.
set -eu
out=$(mktemp -d)
echo "Results in $out"
for name in baseline production; do
  d="$out/$name"
  mkdir -p "$d/Surface"
  cp src/Surface/Prove.hs src/Surface/Linear.hs "$d/Surface/"
  if [ "$name" = baseline ]; then
    patch -R -s -d "$d" -p1 < experiments/branch-demand.patch
    patch -R -s -d "$d" -p1 < experiments/branch-join.patch
    patch -R -s -d "$d" -p1 < experiments/prover-performance.patch
  fi
  cabal exec --offline -- ghc -package newlang -O1 -Wall -Werror -Wno-name-shadowing \
    -Wno-unused-do-bind -Wno-x-partial -rtsopts -with-rtsopts=-T -i"$d" -outputdir "$d" \
    experiments/ProverPerformance.hs -o "$d/bench" -v0
  "$d/bench" --report test/cases/ok*.surface test/cases/bad*.surface examples/*.surface >"$d/proofs"
  "$d/bench" --budget-check
  "$d/bench" test/cases/ok*.surface examples/*.surface >"$d/results.csv"
  echo "$name"
  cat "$d/results.csv"
done
diff -u "$out/baseline/proofs" "$out/production/proofs"
echo "Fixture reports match"
d="$out/production"
cp src/Surface/Compile.hs "$d/Surface/"
ghc -O1 -Wall -Werror -i"$d" -outputdir "$d/linear-checks" \
  test/linear/LinearChecks.hs -o "$d/check-linear" -v0
"$d/check-linear"
for probe in Completeness ObligationChecks; do
  cabal exec --offline -- runghc -Wno-x-partial -i"$d" "experiments/$probe.hs"
done
