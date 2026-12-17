#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
variants=(base pairs project combined)
if [[ ${2:-} == strict ]]; then variants=(base combined strict); fi
if [[ ${1:-profile} == sessions ]]; then variants=(base combined); fi
if [[ ${1:-profile} == check && ${2:-} == strict ]]; then variants=(base strict); fi
if [[ ${2:-} == branch ]]; then variants=(base branch); fi
if [[ ${2:-} == direct ]]; then variants=(base branch direct); fi
if [[ ${2:-} == cps ]]; then variants=(base direct cps); fi
for variant in "${variants[@]}"; do
  dir=$tmp/$variant
  mkdir -p "$dir/Backend/Arena" "$dir/obj"
  if [[ $variant != base ]]; then
    file=Backend/Arena/Machine.hs
    patch -sf --fuzz=0 -o "$dir/$file" "arena/$file" < "experiments/Fusion-$variant.patch"
  fi
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$dir" -iarena -iexperiments -itest/arena -iapp -outputdir "$dir/obj" -v0)
  case ${1:-profile} in
    sessions)
      # Capture policy-specific counters before the suite projects them away.
      sed '/(r,y) <- call h input/a\      putStrLn ("TRACE " ++ show (r,y))' \
        test/arena/ReclaimChecks.hs > "$dir/ReclaimChecks.hs"
      ghc "${flags[@]}" test/arena/Main.hs -o "$dir/check"
      "$dir/check" > "$dir/log"
      grep '^TRACE ' "$dir/log" > "$dir/steps"
      cmp "$tmp/base/steps" "$dir/steps"
      wc -l "$dir/steps"
      if [[ ${2:-} == cps ]]; then
        ghc "${flags[@]}" -main-is FusionChecks experiments/FusionChecks.hs -o "$dir/trace"
        "$dir/trace" > "$dir/results"
        cmp "$tmp/base/results" "$dir/results"
        wc -l "$dir/results"
      fi
      continue ;;
    cli) ghc "${flags[@]}" app/Main.hs -o "$dir/check"; echo "$variant $(wc -c < "$dir/check")" >&2; continue ;;
    check)
      ghc "${flags[@]}" test/arena/Main.hs -o "$dir/check"
      "$dir/check"
      ghc "${flags[@]}" -main-is FusionChecks experiments/FusionChecks.hs -o "$dir/trace"
      "$dir/trace" > "$dir/results"
      cmp "$tmp/base/results" "$dir/results"
      wc -l "$dir/results"
      continue ;;
    profile) ;;
    *) echo "expected profile, check, sessions or cli" >&2; exit 1 ;;
  esac
  ghc "${flags[@]}" -main-is CellStudy experiments/CellStudy.hs experiments/ExecutionProfile.hs -o "$dir/run"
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
  n=$((n * ${FUSION_SCALE:-1}))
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
measure sum examples/sumlist.surface 3000 "[$(seq -s, 1 16)]"
measure reverse test/cases/ok_local_rev.surface 2000 "[$(seq -s, 1 64)]"
measure fib14 test/cases/ok_fib.surface 300 14
