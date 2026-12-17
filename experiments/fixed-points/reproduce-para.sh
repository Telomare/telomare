#!/bin/sh
# Usage from the repository root: sh experiments/fixed-points/reproduce-para.sh
set -eu
dir=experiments/fixed-points
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp "$dir"/BinaryLayer.surface "$dir"/OriginalChild.surface "$out/"
# Use the current primitive for both variants.
sed -e 's/export (Fix, /export (/' -e '/^data /d' \
    -e 's/^embed x = .*/embed = PackFix/' -e 's/^project (In .*/project (PackFix x) = x/' \
    "$dir/Fixed.surface" > "$out/paired"
cp "$out/paired" "$out/Fixed.surface"
compiler=${NEWLANG:-newlang}
limit=${LIMIT:-10}
probe() {
  printf '%s\n' "$1"
  timeout "$limit" "$compiler" types "$out/OriginalChild.surface" >/dev/null
  time timeout "$limit" "$compiler" check "$out/OriginalChild.surface"
}
probe 'Paired worker'
sed '/^para ops alg t =/c\
para ops alg t = alg (fmap ops (\\child -> (child, para ops alg child)) (project t))
/^annotate ops alg t =/d' "$out/paired" > "$out/Fixed.surface"
probe 'Inline callback'
