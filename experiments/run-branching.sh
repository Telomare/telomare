#!/bin/sh
# Run after cabal build --offline lib:newlang. Only patch temporary copies.
set -eu
out=$(mktemp -d)
echo "Results in $out"
for name in baseline demand product join production; do
  d="$out/$name"
  mkdir -p "$d/Surface"
  cp src/Surface/Prove.hs src/Surface/Linear.hs "$d/Surface/"
  case "$name" in
    baseline|product|join) patch -R -s -d "$d" -p1 < experiments/branch-demand.patch ;;
    demand)
      grep -q 'trial = run True (fst (slice' "$d/Surface/Prove.hs"
      sed -i 's/trial = run True (fst (slice/trial = run False (fst (slice/' "$d/Surface/Prove.hs" ;;
  esac
  case "$name" in
    baseline|product) patch -R -s -d "$d" -p1 < experiments/branch-join.patch ;;
  esac
  if [ "$name" = product ]; then
    patch -s -d "$d" -p1 < experiments/branch-product.patch
  fi
  cabal exec --offline -- ghc -package newlang -O1 -Wall -Werror -Wno-name-shadowing \
    -Wno-unused-do-bind -Wno-x-partial -rtsopts -with-rtsopts=-T -i"$d" -outputdir "$d" \
    experiments/ProverPerformance.hs -o "$d/bench" -v0
  echo "$name"
  "$d/bench" --report test/cases/ok*.surface test/cases/bad*.surface examples/*.surface >"$d/proofs"
  diff -u "$out/baseline/proofs" "$d/proofs"
  "$d/bench" --suite test/cases/ok*.surface examples/*.surface
  "$d/bench" --shared
  "$d/bench" --branches 5 9 12 15 >"$d/results.csv"
  if [ "$name" = join ] || [ "$name" = production ]; then
    "$d/bench" --branches 64 >>"$d/results.csv"
  fi
  cat "$d/results.csv"
  if [ "$name" != baseline ]; then
    cp src/Surface/Compile.hs "$d/Surface/"
    for probe in Completeness ObligationChecks; do
      cabal exec --offline -- runghc -Wno-x-partial -i"$d" "experiments/$probe.hs"
    done
  fi
done
