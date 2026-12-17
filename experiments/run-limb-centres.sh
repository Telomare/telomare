#!/usr/bin/env bash
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
if [[ ${1:-current} == baseline ]]; then
  mkdir -p "$out/Backend/Arena"
  cp arena/Backend/Arena/{Machine,Workspace}.hs "$out/Backend/Arena/"
  patch -sfR -p2 --fuzz=0 -d "$out" < experiments/Limb-compact.patch
fi
ghc -O1 -prof -fprof-auto-top -fexternal-interpreter -rtsopts -Wno-x-partial \
  -isrc -i"$out" -iarena -iapp -outputdir "$out" app/Main.hs -o "$out/app" -v0
exe=$(cabal list-bin --offline exe:newlang)
echo 'program,records,phase,ticks,allocated_bytes,percent,transfers_per_record'
profile() {
  name=$1 n=$2 file=$3 input=$4
  shift 4
  awk -v n="$n" -v v="$input" 'BEGIN{for(i=0;i<n;i++)print v}' >"$out/in"
  "$out/app" stream "$file" --backend arena "$@" +RTS -pj -i0.0001 "-po$out/$name" -RTS < "$out/in" > "$out/$name.output"
  test "$(wc -l < "$out/$name.output")" -eq "$n"
  "$exe" stream "$file" --backend interpreter --model digits < "$out/in" > "$out/expected"
  cmp "$out/expected" "$out/$name.output"
  jq -r --arg case "$name" --argjson records "$n" -f experiments/LimbCentres.jq "$out/$name.prof"
}
profile gcdWide 3000 examples/gcd.surface '(340282366920938463463374607431768211455,18446744073709551617)'
profile gcdMixed 3000 examples/gcd.surface '(6277101735386680763835789423207666416102355444464033278329,170141183460469231731687303715884182271)'
profile gcdFib 3000 examples/gcd.surface '(3691087032412706639440686994833808526209,2281217241465037496128651402858212007295)'
