#!/bin/sh
# Run from the repository root.
set -eu
exp=experiments/proof-ir
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Surface"
cp src/Surface/Linear.hs "$work/Surface/"
cp experiments/ProverProbe.hs "$work/"
. "$exp/atom.sh"
# Import the original experiment inputs without modifying their Main modules.
for m in Completeness ObligationChecks; do
  sed "s/^module Main (main) where/module $m where/" "experiments/$m.hs" > "$work/$m.hs"
done
cabal build --offline lib:newlang
cabal exec --offline -- ghc --make -v0 -XGHC2021 -O1 -Wall -Wno-name-shadowing -Wno-x-partial \
  -rtsopts -with-rtsopts="-T -A64m" -iexperiments/shape-inference -package=newlang -i"$work" -i"$exp" -outputdir "$work/obj" \
  "$exp/Study.hs" -o "$work/study"
if [ "$#" = 0 ]; then
  set -- test/cases/ok_*.surface test/cases/bad_*.surface examples/*.surface self-host/*Main.surface
fi
"$work/study" "$@"
