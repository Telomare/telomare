#!/bin/sh
# Run from the repository root. No cached proofs.
set -eu
exp=experiments/caller-facts
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Surface"
cp src/Surface/Prove.hs "$work/Surface/"
probe() {
  ghc --make -v0 -O1 -XGHC2021 -Wno-x-partial -i"$work" -isrc -iexperiments \
    -outputdir "$work/obj" "$1" -o "$work/check"
}
compare() {
  probe "$exp/Study.hs"
  "$work/check" "$1" "$work/$1.out" test/cases/ok*.surface test/cases/bad*.surface examples/*.surface
}
patch -R -s -d "$work" -p1 --fuzz=0 < "$exp/groups.patch"
compare stock
cp src/Surface/Prove.hs "$work/Surface/"
compare trial
diff -u "$work/stock.out" "$work/trial.out"
echo "Diagnostics, Core IDs and proof reports agree"
for name in Completeness ObligationChecks; do
  probe "experiments/$name.hs"
  "$work/check"
done
