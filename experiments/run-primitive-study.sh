#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Reconstruct the baseline before applying each independent candidate.
file=Backend/Arena/Machine.hs
patch -sfR --fuzz=0 -o "$tmp/base.hs" "arena/$file" < experiments/Primitive-strict.patch
variants=(base args fast slot)
if [[ ${2:-} == lean ]]; then variants=(base slot lean); fi
if [[ ${1:-} == sessions ]]; then variants=(base slot lean fast args); fi
if [[ ${2:-} == stack ]]; then variants=(base lean stack); fi
if [[ ${2:-} == strict ]]; then variants=(base strict fused); fi
for variant in "${variants[@]}"; do
  dir=$tmp/$variant
  mkdir -p "$dir/Backend/Arena" "$dir/obj"
  if [[ $variant == base ]]; then
    cp "$tmp/base.hs" "$dir/$file"
  else
    patchName=$variant
    if [[ $variant == stack ]]; then patchName=lean; fi
    if [[ $variant == fused ]]; then patchName=strict; fi
    patch -sf --fuzz=0 -o "$dir/$file" "$tmp/base.hs" < "experiments/Primitive-$patchName.patch"
    if [[ $variant == stack || $variant == fused ]]; then
      patch -sf --fuzz=0 "$dir/$file" < experiments/Fusion-direct.patch
    fi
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
      for suite in FusionChecks PrimitiveChecks; do
        ghc "${flags[@]}" -main-is "$suite" "experiments/$suite.hs" -o "$dir/trace"
        "$dir/trace" > "$dir/$suite.results"
        cmp "$tmp/base/$suite.results" "$dir/$suite.results"
        wc -l "$dir/$suite.results"
      done
      continue ;;
    cli) ghc "${flags[@]}" app/Main.hs -o "$dir/check"; echo "$variant $(wc -c < "$dir/check")" >&2; continue ;;
    profile) ;;
    *) echo "expected profile, sessions or cli" >&2; exit 1 ;;
  esac
  ghc "${flags[@]}" -main-is PrimitiveStudy experiments/PrimitiveStudy.hs experiments/CellStudy.hs experiments/ExecutionProfile.hs -o "$dir/run"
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
  n=$((n * ${PRIMITIVE_SCALE:-1}))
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
