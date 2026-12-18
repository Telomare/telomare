#!/bin/sh
# Compare lookup strategies on the same pinned Unicode data.
set -eu
study=experiments/lexer-design
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/single"
cp self-host/*.surface "$study/Points.surface" "$work/single/"
patch -R -s -d "$work/single" -p1 --fuzz=0 < "$study/lexer.patch"
sed '/^request (PackFix/,$d' "$work/single/Main.surface" > "$work/single/Wire.surface"
patch -s -d "$work/single" -p1 --fuzz=0 < "$study/buckets.patch"
for mode in tree two; do
  cp -R "$work/single" "$work/$mode"
  patch -s -d "$work/$mode" -p1 --fuzz=0 < "$study/$mode.patch"
done
cp -R "$work/single" "$work/demand"
sed -f "$study/on-demand.sed" "$work/single/Scanner.surface" > "$work/demand/Scanner.surface"
echo 'rawTokens source = scan source (Pos 1 1) [] source' >> "$work/demand/Scanner.surface"
sed 's/(Point c (classify c):acc)/(c:acc)/' "$study/Points.surface" > "$work/demand/Points.surface"
ghc --make -v0 -O1 -XGHC2021 -Wno-x-partial -isrc -i"$study" -outputdir "$work/obj" \
    -main-is Compare "$study/Compare.hs" self-host/Check.hs -o "$work/compare"
"$work/compare" "$work"
