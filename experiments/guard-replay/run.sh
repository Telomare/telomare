#!/bin/sh
# Run from the repository root. Compare the current prover with the
# previous one and a variant of it on exactly the same elaborated IR.
set -eu
exp=experiments/guard-replay
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Surface"
cp src/Surface/Linear.hs src/Surface/Shape.hs "$work/Surface/"
git show a8d71c9:src/Surface/Prove.hs > "$work/Prove.hs"
sed 's/^module Surface.Prove /module Seed /' "$work/Prove.hs" > "$work/Seed.hs"

# Relax ordinary calls, but keep the original rule for waking suspended calls.
sed -e 's/^module Surface.Prove /module Initial /' \
    -e 's/^shouldUnfold :: Cx/shouldUnfold :: Bool -> Cx/' \
    -e 's/^shouldUnfold cx i args/shouldUnfold initial cx i args/' \
    -e 's/knownTests = not (null scrut) \&\& all/knownTests = not (null scrut) \&\& (if initial then any else all)/' \
    -e 's/unf <- shouldUnfold cx i args/unf <- shouldUnfold True cx i args/' \
    -e 's/unf <- shouldUnfold cx (stInst/unf <- shouldUnfold False cx (stInst/' \
    "$work/Prove.hs" > "$work/Initial.hs"

cabal build --offline lib:newlang
cabal exec --offline -- ghc --make -v0 -XGHC2021 -O1 -Wall -Wno-name-shadowing -Wno-x-partial \
  -package=newlang -i"$work" -iself-host -outputdir "$work/obj" \
  "$exp/Study.hs" -o "$work/study"
"$work/study"
