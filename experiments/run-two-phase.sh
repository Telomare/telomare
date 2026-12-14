#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
git show e29462ad4c4460e0d6277e652105241eec79ff86:src/Surface/Lower.hs > "$out/Lower.hs"
sed 's/^module Surface.Lower /module BaselineLower /' "$out/Lower.hs" > "$out/BaselineLower.hs"
ghc -v0 -O1 -XGHC2021 -Wno-x-partial -i"$out" -isrc -iarena -outputdir "$out" \
    experiments/TwoPhaseStudy.hs -o "$out/study"
"$out/study"
