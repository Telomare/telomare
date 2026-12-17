#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
file=Backend/Arena/Machine.hs
build() {
  local variant=$1 main=$2
  local dir=$tmp/$variant
  mkdir -p "$dir/Backend/Arena" "$dir/obj"
  # Reconstruct the dispatcher from before the counter and tape changes.
  patch -sfR --fuzz=0 -o "$dir/$file" "arena/$file" < experiments/Cell-both.patch
  if [[ $variant != unit ]]; then
    patch -sfR --fuzz=0 --no-backup-if-mismatch "$dir/$file" < experiments/Dispatcher-unit.patch
    if [[ $variant == word ]]; then
      patch -sf --fuzz=0 "$dir/$file" < experiments/Dispatcher-word.patch
    fi
  fi
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$dir" -iarena -iexperiments -itest/arena -iapp -outputdir "$dir/obj" \
    -rtsopts "$main" -o "$dir/check" -v0
}
case ${1:-profile} in
  check)
    # Capture all the step statistics before ReclaimChecks projects
    # away policy-dependent counters. Compare like policies across builds.
    for variant in base unit; do
      mkdir -p "$tmp/$variant"
      sed '/(r,y) <- call h input/a\      putStrLn ("TRACE " ++ show (r,y))' \
        test/arena/ReclaimChecks.hs > "$tmp/$variant/ReclaimChecks.hs"
      build "$variant" test/arena/Main.hs
      "$tmp/$variant/check" > "$tmp/$variant.log"
      grep '^TRACE ' "$tmp/$variant.log" > "$tmp/$variant.trace"
    done
    cmp "$tmp/base.trace" "$tmp/unit.trace"
    echo "Matching step results and refusals: $(wc -l < "$tmp/unit.trace")"
    grep -v '^TRACE ' "$tmp/unit.log"
    exit 0 ;;
  profile)
    for variant in base word unit; do
      build "$variant" experiments/ExecutionProfile.hs
      "$tmp/$variant/check" > "$tmp/$variant.csv"
      cut -d, -f1-7 "$tmp/$variant.csv" > "$tmp/$variant.counts"
      cmp "$tmp/base.counts" "$tmp/$variant.counts"
      if [[ $variant == base ]]; then echo "variant,$(head -1 "$tmp/base.csv")"; fi
      tail -n +2 "$tmp/$variant.csv" | sed "s/^/$variant,/"
    done
    exit 0 ;;
  cli)
    for variant in base unit; do
      build "$variant" app/Main.hs
      echo "$variant CLI bytes $(wc -c < "$tmp/$variant/check")" >&2
    done ;;
  *) echo 'expected profile, check or cli' >&2; exit 1 ;;
esac

modes=(base unit digits)
measure() {
  local name=$1 src=$2 n=$3 value=$4 mode round idx start end
  awk -v n="$n" -v x="$value" 'BEGIN { for(i=0;i<n;i++)print x }' > "$tmp/input"
  "$tmp/base/check" stream "$src" --backend interpreter --model digits < "$tmp/input" > "$tmp/expected"
  test "$(wc -l < "$tmp/expected")" -eq "$n"
  for round in {0..8}; do
    for idx in {0..2}; do
      mode=${modes[(round+idx)%3]}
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
measure counter examples/counter.surface 30000 1
measure gcd examples/gcd.surface 1500 '(55,34)'
measure sum examples/sumlist.surface 3000 "[$(seq -s, 1 16)]"
measure reverse test/cases/ok_local_rev.surface 2000 "[$(seq -s, 1 64)]"
measure fib test/cases/ok_fib.surface 1000 7
measure fib14 test/cases/ok_fib.surface 300 14
measure gcdWide examples/gcd.surface 5000 '(340282366920938463463374607431768211455,18446744073709551617)'
