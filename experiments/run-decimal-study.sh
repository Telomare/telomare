#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for variant in base chunk tight; do
  dir=$tmp/$variant
  mkdir -p "$dir/Backend/Arena" "$dir/obj"
  if [[ $variant != tight ]]; then
    cp arena/Backend/Arena/{Boundary,Workspace}.hs "$dir/Backend/Arena/"
    patch -sfR -p2 --fuzz=0 -d "$dir" < experiments/Decimal-tight.patch
    if [[ $variant == chunk ]]; then
      patch -sf -p2 --fuzz=0 -d "$dir" < experiments/Decimal-chunk.patch
    fi
  fi
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$dir" -iarena -iexperiments -itest/arena -iapp -outputdir "$dir/obj" -v0)
  case ${1:-profile} in
    cli) ghc "${flags[@]}" app/Main.hs -o "$dir/check"; continue ;;
    check)
      ghc "${flags[@]}" test/arena/Main.hs -o "$dir/check"
      "$dir/check"
      ghc "${flags[@]}" -main-is DecimalChecks test/arena/DecimalChecks.hs -o "$dir/trace"
      "$dir/trace" > "$dir/results"
      cmp "$tmp/base/results" "$dir/results"
      wc -l "$dir/results"
      continue ;;
    profile) ;;
    *) echo "expected profile, check or cli" >&2; exit 1 ;;
  esac
  ghc "${flags[@]}" -main-is DecimalStudy experiments/DecimalStudy.hs experiments/ExecutionProfile.hs -o "$dir/run"
  "$dir/run" > "$dir/data"
  cut -d, -f1-2 "$dir/data" > "$dir/counts"
  cmp "$tmp/base/counts" "$dir/counts"
  if [[ $variant == base ]]; then echo "variant,$(head -1 "$dir/data")"; fi
  tail -n +2 "$dir/data" | sed "s/^/$variant,/"
done
[[ ${1:-profile} == cli ]] || exit 0
modes=(base chunk tight digits)
measure() {
  local name=$1 src=$2 n=$3 value=$4 mode round idx start end
  awk -v n="$n" -v x="$value" 'BEGIN { for(i=0;i<n;i++)print x }' > "$tmp/input"
  "$tmp/base/check" stream "$src" --backend interpreter --model digits < "$tmp/input" > "$tmp/expected"
  test "$(wc -l < "$tmp/expected")" -eq "$n"
  for round in {0..11}; do
    for idx in {0..3}; do
      mode=${modes[(round+idx)%4]}
      local cmd=("$tmp/$mode/check" stream "$src" --backend arena)
      if [[ $mode == digits ]]; then cmd=("$tmp/base/check" stream "$src" --backend interpreter --model digits); fi
      start=$(date +%s%N)
      "${cmd[@]}" < "$tmp/input" > "$tmp/output"
      end=$(date +%s%N)
      cmp "$tmp/expected" "$tmp/output"
      echo "$name,$n,$round,$mode,$((end-start))"
    done
  done
}
echo program,records,round,engine,elapsed_ns
measure gcd examples/gcd.surface 12000 '(55,34)'
measure gcdWide examples/gcd.surface 5000 '(340282366920938463463374607431768211455,18446744073709551617)'
measure gcdMixed examples/gcd.surface 1500 '(6277101735386680763835789423207666416102355444464033278329,170141183460469231731687303715884182271)'
measure gcdFib examples/gcd.surface 500 '(3691087032412706639440686994833808526209,2281217241465037496128651402858212007295)'
echo 'step (_, (s, i)) = (s, i)' > "$tmp/echo.surface"
measure wideEcho "$tmp/echo.surface" 5000 '340282366920938463463374607431768211455'
measure longEcho "$tmp/echo.surface" 500 "1$(printf '%0300d' 0)"
