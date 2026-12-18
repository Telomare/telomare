#!/bin/sh
# Run from the repository root.
set -eu
study=experiments/match-specialization
origins=experiments/child-origins
scope=experiments/scoped-traversal
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/Surface"
cp "$scope"/Syntax.surface "$scope"/Scope.surface "$scope"/RawWalk.surface "$scope"/Fused.surface \
  "$origins"/*.surface "$study"/*.surface "$work/"

check() {
  ghc --make -v0 -XGHC2021 -O1 -Wno-x-partial -i"$work/src" -isrc -i"$origins" \
    -outputdir "$work/obj" -main-is Probe "$study/Probe.hs" "$origins/Check.hs" \
    "$scope/Study.hs" -o "$work/probe"
  "$work/probe" "$1" "$work" lib/*.surface examples/surface/*.surface "$scope"/*.surface
  if [ "$1" != stock ]; then
    for pass in Consumer Delayed; do
      perl "$study/normalize.pl" "$work/$pass.ir" > "$work/$pass.normal"
    done
    cmp "$work/Consumer.normal" "$work/Delayed.normal"
    echo "Reachable erased IR listings agree after renaming"
  fi
}

# The current type checker distinguishes checked numerals and impossible
# fallback rows. Translate them to the old checker's representation for
# the three historical elaborators only.
git show a27a7b3:src/Surface/Elab.hs > "$work/historical.hs"
sed -e '/^headPat env p = case p of$/a\  PCheckedNat n -> headPat env (PNat n)' \
    -e '/^eval env e args = case e of$/a\  EUnreachable -> eval env (ENat 0) args' \
    "$work/historical.hs" > "$work/src/Surface/Elab.hs"
check stock
patch -s -d "$work" -p1 --fuzz=0 < "$study/split.patch"
# Termination checking no longer takes the set of linear measures.
sed 's/checkTermination IS\.empty/checkTermination/' "$work/src/Surface/Elab.hs" > "$work/retry"
sed 's/^eager = False$/eager = True/' "$work/retry" > "$work/src/Surface/Elab.hs"
check eager
cp "$work/retry" "$work/src/Surface/Elab.hs"
check retry
cp src/Surface/Elab.hs "$work/src/Surface/Elab.hs"
check targeted
