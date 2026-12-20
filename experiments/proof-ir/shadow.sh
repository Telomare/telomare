#!/bin/sh
# Run from the repository root. Select the temporary copy of Surface.Prove
# ahead of src. All other test and compiler modules come from the tree.
set -eu
exp=experiments/proof-ir
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Surface"
. "$exp/atom.sh"
sed '/^import Control.Monad$/aimport qualified Shadow
s/^prove prog =$/prove prog = Shadow.observe prog (seedProve prog)\n\nseedProve :: Program -> ([Failure], IS.IntSet)\nseedProve prog =/' \
  src/Surface/Prove.hs > "$work/Surface/Prove.hs"
grep -q 'Shadow.observe' "$work/Surface/Prove.hs"
ghc --make -v0 -j4 -XGHC2021 -O1 -Wno-x-partial -i"$work" -i"$exp" -isrc -itest \
  -outputdir "$work/obj" -with-rtsopts=-A64m test/Main.hs -o "$work/check"
"$work/check" 2>"$work/log" || { tail -25 "$work/log"; exit 1; }
grep '^proof-ir ' "$work/log" | grep -Ev ' (both|neither) atom-agrees ' || true
awk '/^proof-ir / {counts[$2]++; counts[$3]++; n++} END {if (!n) exit 1; for (i in counts) print i,counts[i]}' "$work/log"
