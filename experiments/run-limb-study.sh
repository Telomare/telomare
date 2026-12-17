#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
variants=(base inline skip fused)
if [[ ${2:-} == compact ]]; then variants=(base skip compact); fi
if [[ ${1:-profile} == controls ]]; then variants=(base compact); fi
for variant in "${variants[@]}"; do
  dir=$tmp/$variant
  mkdir -p "$dir/Backend/Arena" "$dir/obj"
  if [[ $variant != compact ]]; then
    cp arena/Backend/Arena/{Machine,Workspace}.hs "$dir/Backend/Arena/"
    patch -sfR -p2 --fuzz=0 -d "$dir" < experiments/Limb-compact.patch
    if [[ $variant != base ]]; then
      patch -sf -p2 --fuzz=0 -d "$dir" < "experiments/Limb-$variant.patch"
    fi
  fi
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$dir" -iarena -iexperiments -itest/arena -iapp -outputdir "$dir/obj" -v0)
  case ${1:-profile} in
    cli) ghc "${flags[@]}" app/Main.hs -o "$dir/check"; echo "$variant $(wc -c < "$dir/check")" >&2; continue ;;
    check)
      ghc "${flags[@]}" test/arena/Main.hs -o "$dir/check"
      "$dir/check"
      ghc "${flags[@]}" -main-is LimbChecks experiments/LimbChecks.hs -o "$dir/trace"
      "$dir/trace" > "$dir/results"
      cmp "$tmp/base/results" "$dir/results"
      wc -l "$dir/results"
      continue ;;
    controls) ghc "${flags[@]}" experiments/ExecutionProfile.hs -o "$dir/run" ;;
    profile) ;;
    *) echo "expected profile, controls, check or cli" >&2; exit 1 ;;
  esac
  if [[ ${1:-profile} != controls ]]; then
    ghc "${flags[@]}" -main-is LimbStudy experiments/LimbStudy.hs experiments/DivisionStudy.hs experiments/ExecutionProfile.hs -o "$dir/run"
  fi
  "$dir/run" > "$dir/data"
  cut -d, -f1-7 "$dir/data" > "$dir/counts"
  cmp "$tmp/base/counts" "$dir/counts"
  if [[ $variant == base ]]; then echo "variant,$(head -1 "$dir/data")"; fi
  tail -n +2 "$dir/data" | sed "s/^/$variant,/"
done
[[ ${1:-profile} == cli ]] || exit 0
modes=("${variants[@]}" digits)
count=${#modes[@]}
measure() {
  local name=$1 src=$2 n=$3 value=$4 mode round idx start end
  awk -v n="$n" -v x="$value" 'BEGIN { for(i=0;i<n;i++)print x }' > "$tmp/input"
  "$tmp/base/check" stream "$src" --backend interpreter --model digits < "$tmp/input" > "$tmp/expected"
  test "$(wc -l < "$tmp/expected")" -eq "$n"
  for ((round=0;round<2*count;round++)); do
    for ((idx=0;idx<count;idx++)); do
      mode=${modes[(round+idx)%count]}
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
