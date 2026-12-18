#!/bin/sh
# Run from the repository root. Build the old seed outside the working tree.
set -eu
study=$PWD/experiments/typed-boundary
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
baseline=25ea61c7020b14cacbc61a0a48c9381fbc975c8d
mkdir -p "$work/old" "$work/ref/examples/surface" "$work/results/examples/surface"
git archive "$baseline" src lib examples runtime > "$work/old.tar"
tar -xf "$work/old.tar" -C "$work/old"
(
  cd "$work/old"
  ghc --make -v0 -O0 -j3 -XGHC2021 -Wno-x-partial -isrc -outputdir "$work/oldobj" \
    -main-is Emit "$study/Emit.hs" -o "$work/emit-old"
  grep -rl --include='*.surface' '^step\b' examples | sort > "$work/programs"
)
test -s "$work/programs"
cabal build --offline exe:newlang
cabal exec --offline -- ghc -v0 -O1 -package newlang -outputdir "$work/obj" \
  -main-is Emit "$study/Emit.hs" -o "$work/emit-new"
cabal exec --offline -- ghc -v0 -O1 -package newlang -outputdir "$work/obj" \
  "$study/Compare.hs" -o "$work/compare"

: > "$work/changed"
while read -r file; do
  "$work/emit-old" "$work/old/$file" > "$work/ref/$file.core"
  "$work/emit-new" "$file" > "$work/results/$file.core"
  cmp -s "$work/ref/$file.core" "$work/results/$file.core" || echo "$file" >> "$work/changed"
done < "$work/programs"

cat > "$work/RawCounter.surface" <<'OLD'
counter :: Raw -> Raw -> (Raw, Raw)
counter s i = let n = rawAdd s i in (n,n)
step (_, (s,i)) = counter s i
OLD
"$work/emit-old" "$work/RawCounter.surface" > "$work/RawCounter.core"
"$work/emit-old" "$study/Checked.surface" > "$work/Checked.core"
"$work/emit-new" examples/surface/CheckedCounter.surface > "$work/Counter.core"
"$work/emit-new" examples/surface/Stats.surface > "$work/Stats.core"
cmp "$work/Checked.core" "$work/Counter.core"
"$work/compare" "$work"
test ! -s "$work/changed"
