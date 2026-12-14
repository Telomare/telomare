#!/usr/bin/env bash
# Capture the actual optimized dispatch arms, without profiling instrumentation.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
file=Backend/Arena/Machine.hs
ghc --version
for variant in branch direct cps; do
  dir="$tmp/$variant"
  mkdir -p "$dir/Backend/Arena"
  patch -sf --fuzz=0 -o "$dir/$file" "arena/$file" < "experiments/Fusion-$variant.patch"
  ghc -XGHC2021 -O1 -Wno-x-partial -isrc -i"$dir" -iarena -outputdir "$dir/obj" \
    -ddump-stg-final -ddump-cmm -ddump-to-file -dsuppress-all -v0 "$dir/$file"
  stem="$dir/${file%.hs}"
  # The first two columns of each STG arm identify the constructor and
  # its operands. Ignore occurrences that construct the tape itself.
  echo "=== $variant ==="
  sed -n '/^ *TestLeft .* ->$/,/^ *\(Halt\|PairTwice\) /p' "$stem.dump-stg-final" |
    sed 's/^ *//' > "$dir/arms"
  grep -E '^(TestLeft|TestRight) |W64#!|Right!|wideTail' "$dir/arms"
  if [[ $variant == branch ]]; then
    # Use the STG payload names to find the corresponding Cmm block.
    sed -n 's/.*W64#! \[\([^]]*\)\].*/\1/p' "$dir/arms" |
      while read -r payload; do
        grep -F -A4 "_${payload##*_}::I64 = I64[" "$stem.dump-cmm"
      done
  fi
done
