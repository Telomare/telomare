#!/bin/sh
# Run from the repository root.
set -eu
study=experiments/scoped-traversal
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for change in Partial Concat; do
  mkdir "$work/$change"
  cp "$study/Fixed.surface" "$work/$change/$change.surface"
  cp "$study/Scope.surface" "$study/Syntax.surface" "$work/$change/"
done
sed 's/^name x = readNat 0 x$/name = readNat 0/' "$study/Syntax.surface" > "$work/Partial/Syntax.surface"
for module in Syntax Scope; do
  sed '/^collect /d;s/collect /concatMap /g' "$study/$module.surface" > "$work/Concat/$module.surface"
done

ghc --make -O1 -v0 -XGHC2021 -Wno-x-partial -isrc \
  -outputdir "$work/obj" "$study/Study.hs" -o "$work/study"
"$work/study" "$work" lib/*.surface examples/surface/*.surface "$study"/*.surface
