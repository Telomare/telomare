#!/usr/bin/env bash
# Keep the dispatch call and the entry to the fallback and small workers.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Reconstruct the baseline before applying each independent candidate.
file=Backend/Arena/Machine.hs
patch -sfR --fuzz=0 -o "$tmp/base.hs" "arena/$file" < experiments/Primitive-strict.patch
ghc --version
for variant in base args fast slot lean strict; do
  dir=$tmp/$variant
  mkdir -p "$dir/Backend/Arena"
  if [[ $variant == base ]]; then
    cp "$tmp/base.hs" "$dir/$file"
  else
    patch -sf --fuzz=0 -o "$dir/$file" "$tmp/base.hs" < "experiments/Primitive-$variant.patch"
  fi
  ghc -XGHC2021 -O1 -Wno-x-partial -isrc -i"$dir" -iarena -outputdir "$dir/obj" \
    -ddump-stg-final -ddump-to-file -dsuppress-all -v0 "$dir/$file"
  echo "=== $variant ==="
  sed 's/^ *//;s/ *$//' "$dir/${file%.hs}.dump-stg-final" |
    awk '/^Compute .* ->$/ {call=1}
         call {print}
         call && /^(\$w)?(primitive|compute)_/ {call=0}
         /^(general_|\$wsmall_).* =$/ {lines=7}
         /^\$wsmall_.* =$/ {worker=1}
         worker && /quotRemWord#/ {lines=15;worker=0}
         lines>0 {print; lines--}'
done
