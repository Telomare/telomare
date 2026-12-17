#!/bin/sh
# Run from the repository root.
set -eu
exp=experiments/proof-search
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/Surface" "$work/paired" "$work/inline" "$work/seed"
cp src/Surface/Prove.hs "$work/src/Surface/"
cp self-host/*.surface "$work/seed/"
patch -s -d "$work/seed" -p1 --fuzz=0 < experiments/lexer-design/order.patch
# Record each accepted program so opposite changes cannot cancel in the count.
sed '/^        pure 1/i\
        putStrLn src' experiments/ObligationChecks.hs > "$work/Accepted.hs"
grep -q 'putStrLn src' "$work/Accepted.hs"
# Same two variants as experiments/fixed-points/reproduce-para.sh.
dir=experiments/fixed-points
cp "$dir/BinaryLayer.surface" "$dir/OriginalChild.surface" "$work/paired/"
sed -e 's/export (Fix, /export (/' -e '/^data /d' \
    -e 's/^embed x = .*/embed = PackFix/' -e 's/^project (In .*/project (PackFix x) = x/' \
    "$dir/Fixed.surface" > "$work/paired/Fixed.surface"
cp "$work/paired/"*.surface "$work/inline/"
sed '/^para ops alg t =/c\
para ops alg t = alg (fmap ops (\\child -> (child, para ops alg child)) (project t))
/^annotate ops alg t =/d' "$work/paired/Fixed.surface" > "$work/inline/Fixed.surface"

build_probe() {
  ghc --make -v0 -O1 -XGHC2021 -Wno-x-partial -i"$work/src" -isrc -iexperiments \
    -outputdir "$work/obj" "$@" -o "$work/probe"
}
compare() {
  build_probe -main-is Search "$exp/Search.hs" self-host/Check.hs
  "$work/probe" "$work" "$1" test/cases/ok*.surface test/cases/bad*.surface examples/*.surface self-host/Main.surface
  build_probe "$work/Accepted.hs"
  "$work/probe" > "$work/$1.checks"
  tail -1 "$work/$1.checks"
  if [ "${BENCH:-0}" = 1 ]; then
    build_probe -with-rtsopts=-T experiments/ProverPerformance.hs
    "$work/probe" --suite test/cases/ok*.surface examples/*.surface
    "$work/probe" --suite self-host/Main.surface
  fi
}
# Reconstruct the previous prover only in the temporary source tree.
patch -R -s -d "$work/src" -p1 --fuzz=0 < experiments/caller-facts/groups.patch
patch -R -s -d "$work" -p1 --fuzz=0 < "$exp/instance.patch"
compare stock
patch -s -d "$work" -p1 --fuzz=0 < "$exp/instance.patch"
compare trial
diff -u "$work/stock" "$work/trial"
diff -u "$work/stock.checks" "$work/trial.checks"
echo "Diagnostics, Core IDs, proof reports and generated outcomes agree"
build_probe experiments/Completeness.hs
"$work/probe"
build_probe experiments/ProverPerformance.hs
"$work/probe" --shared
