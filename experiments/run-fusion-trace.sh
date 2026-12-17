#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
file=Backend/Arena/Machine.hs
if [[ ${1:-base} == combined ]]; then
  patch -sf --fuzz=0 -o "$tmp/source.hs" "arena/$file" < experiments/Fusion-combined.patch
else
  cp "arena/$file" "$tmp/source.hs"
fi
mkdir -p "$tmp/Backend/Arena"
sed -e '/^import Data.Bits/a import Debug.Trace (trace)' \
    -e '/^  | Halt !Int$/a\  deriving Show' \
    -e 's/go !pc = case tape Arr.! pc of/go !pc = trace ("TRACE " ++ show pc ++ " " ++ show (tape Arr.! pc)) $ case tape Arr.! pc of/' \
    "$tmp/source.hs" > "$tmp/$file"
ghc -XGHC2021 -O1 -Wno-x-partial -isrc -i"$tmp" -iarena -iapp -outputdir "$tmp/obj" app/Main.hs -o "$tmp/app" -v0
echo program,first,second,adjacent_pc,count,instructions
record() {
  local name=$1 file=$2 raw=$3
  echo "$raw" | "$tmp/app" stream "$file" --backend arena >"$tmp/out" 2>"$tmp/log"
  echo "$raw" | "$tmp/app" stream "$file" --backend interpreter --model digits >"$tmp/ref" 2>/dev/null
  cmp "$tmp/ref" "$tmp/out"
  awk -v name="$name" '/^TRACE / {
    if(n++) pairs[last "," $3 "," ($2==pc+1)]++
    last=$3; pc=$2
  } END {if(!n) exit 1; for (k in pairs) print name "," k "," pairs[k] "," n}' "$tmp/log" | LC_ALL=C sort
}
record gcd examples/gcd.surface '(55,34)'
record gcdWide examples/gcd.surface '(340282366920938463463374607431768211455,18446744073709551617)'
record gcdMixed examples/gcd.surface '(6277101735386680763835789423207666416102355444464033278329,170141183460469231731687303715884182271)'
record gcdFib examples/gcd.surface '(3691087032412706639440686994833808526209,2281217241465037496128651402858212007295)'
record sum examples/sumlist.surface "[$(seq -s, 1 16)]"
record reverse test/cases/ok_local_rev.surface "[$(seq -s, 1 64)]"
record fib14 test/cases/ok_fib.surface 14
