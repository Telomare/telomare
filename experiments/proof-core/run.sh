#!/bin/sh
# Run from the repository root. Keep all bootstrap changes in a temporary copy.
set -eu
exp=experiments/proof-core
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sh "$exp/prepare.sh" "$work"
cabal build --offline lib:newlang
cabal exec --offline -- ghc -O1 -v0 -XGHC2021 -Wall -Wno-x-partial \
  -package=newlang -iself-host -outputdir "$work/obj" "$exp/Study.hs" -o "$work/study"
"$work/study" "$work/src" "$@"
