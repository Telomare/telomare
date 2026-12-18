#!/bin/sh
# Compare the old elaborator, the isolated prototype and the current compiler.
set -eu
dir=experiments/recursive-callbacks
out=$(mktemp -d)
echo "Isolated sources and comparison logs in $out"
cabal build --offline lib:internal
mkdir -p "$out/src/Surface/Typed"
git show ccbcace:src/Surface/Elab.hs > "$out/src/Surface/Elab.hs"
cp src/Surface/Typed.hs src/Surface/Compile.hs "$out/src/Surface/"
cp src/Surface/Typed/Verify.hs "$out/src/Surface/Typed/"
for mode in stock prototype current
do
  src="$out/src"
  case "$mode" in
    stock) probe=stock ;;
    prototype) probe=retry; patch -d "$out" -p1 < "$dir/unfold.patch" ;;
    current) probe=retry; src="$out" ;;
  esac
  echo "$mode"
  cabal exec -- ghc -O0 -XGHC2021 -Wno-x-partial \
    -package-id=newlang-0.1.0.0-inplace-internal -i"$src" \
    -outputdir "$out/$mode-obj" "$dir/Retry.hs" -o "$out/$mode"
  "$out/$mode" "$probe"
  "$out/$mode" corpus > "$out/$mode.log"
  cmp "$out/stock.log" "$out/$mode.log"
done
echo "Matching results for $(wc -l < "$out/stock.log") surface cases."
