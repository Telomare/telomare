#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
case "${1:-timing}" in
  timing|baseline|fuel|inline)
    # Recreate the pre-integration machine for the historical controls.
    if [ "${1:-timing}" != timing ]; then
      mkdir -p "$out/Backend/Arena"
      file=Backend/Arena/Machine.hs
      patch -sfR --fuzz=0 -o "$out/cell-base.hs" "arena/$file" < experiments/Cell-both.patch
      patch -sfR --fuzz=0 -o "$out/base.hs" "$out/cell-base.hs" < experiments/Dispatcher-unit.patch
    fi
    if [ "${1:-timing}" = baseline ]; then
      mv "$out/base.hs" "$out/$file"
    elif [ "${1:-timing}" = fuel ]; then
      sed "s/fuel' <- tailV a (At site (d+1) \[next\]) fuel/fuel' <- if fuel < pairTag then pure (fuel-1) else tailV a (At site (d+1) [next]) fuel/" \
        "$out/base.hs" > "$out/$file"
      grep -q "fuel' <- if fuel < pairTag" "$out/$file"
    elif [ "${1:-timing}" = inline ]; then
      awk '/^(cons|tailV) ::/ {print "{-# INLINE " $1 " #-}"} {print}' \
        "$out/base.hs" > "$out/$file"
      grep -q 'INLINE cons' "$out/$file"
      grep -q 'INLINE tailV' "$out/$file"
    fi
    ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
      -isrc -i"$out" -iarena -iexperiments -outputdir "$out" -rtsopts experiments/ExecutionProfile.hs \
      -o "$out/check" -v0
    "$out/check"
    exit 0 ;;
  centres)
    ghc -O1 -prof -fprof-auto-top -fexternal-interpreter -rtsopts -Wno-x-partial \
      -isrc -iarena -iapp -outputdir "$out" app/Main.hs -o "$out/app" -v0 ;;
  *) echo 'expected timing, baseline, fuel, inline or centres' >&2; exit 1 ;;
esac
exe=$(cabal list-bin --offline exe:newlang)
echo 'program,records,phase,ticks,allocated_bytes,percent'
profile() {
  name=$1 n=$2 file=$3 input=$4
  shift 4
  awk -v n="$n" -v v="$input" 'BEGIN{for(i=0;i<n;i++)print v}' >"$out/in"
  "$out/app" stream "$file" --backend arena "$@" +RTS -pj -i0.0001 "-po$out/$name" -RTS < "$out/in" > "$out/$name.output"
  test "$(wc -l < "$out/$name.output")" -eq "$n"
  "$exe" stream "$file" --backend interpreter --model digits < "$out/in" > "$out/expected"
  cmp "$out/expected" "$out/$name.output"
  jq -r --arg case "$name" --argjson records "$n" -f experiments/ExecutionCentres.jq "$out/$name.prof"
}
profile reverse64 6000 test/cases/ok_local_rev.surface "[$(seq -s, 1 64)]"
profile fib7 10000 test/cases/ok_fib.surface 7
profile fib14 350 test/cases/ok_fib.surface 14
profile fib7tight 10000 test/cases/ok_fib.surface 7 --cells 128
cmp "$out/fib7.output" "$out/fib7tight.output"
profile sum16 12000 examples/sumlist.surface "[$(seq -s, 1 16)]"
profile gcd 100000 examples/gcd.surface '(55,34)'
profile counter 150000 examples/counter.surface 1
profile gcdWide 12000 examples/gcd.surface '(340282366920938463463374607431768211455,18446744073709551617)'
