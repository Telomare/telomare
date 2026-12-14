#!/usr/bin/env bash
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
python=${PYTHON:-python3}
export PYTHONDONTWRITEBYTECODE=1
for variant in multi long keep base; do
  obj="$dir/$variant"
  mkdir -p "$obj/Backend/Arena"
  if [[ $variant != base ]]; then
    cp arena/Backend/Arena/{Machine,Workspace}.hs "$obj/Backend/Arena/"
    patch -sf -p2 --fuzz=0 -d "$obj" < "experiments/ResultBatch-$variant.patch"
  fi
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0)
  ghc "${flags[@]}" -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
done
prefix=()
if [[ -n ${FUEL_CPU:-} ]]; then prefix=(taskset -c "$FUEL_CPU"); fi
for trial in ResultBatch ResultBatchRepeat ResultBatchSum ResultBatchKeep ResultBatchKeepRepeat ResultBatchKeepSum; do
  extra=(--results)
  if [[ $trial == *Keep* ]]; then extra+=(--keep); fi
  if [[ $trial == *Repeat ]]; then extra+=(--repeat); fi
  if [[ $trial == *Sum ]]; then extra+=(--sums); fi
  "${prefix[@]}" "$python" experiments/FuelBatch.py "$dir" "${extra[@]}" > "$dir/$trial.csv"
  "$python" experiments/FuelBatch.py --summary "${extra[@]}" < "$dir/$trial.csv" | tee "$dir/${trial}Summary.csv"
done
for variant in base multi long keep; do
  obj="$dir/$variant"
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0 -outputdir "$obj/tests")
  sed '/(r,y) <- call h input/a\      putStrLn ("TRACE " ++ show (r,y))' \
    test/arena/ReclaimChecks.hs > "$obj/ReclaimChecks.hs"
  ghc "${flags[@]}" test/arena/Main.hs -o "$obj/test"
  "$obj/test" > "$obj/log"
  grep '^TRACE ' "$obj/log" > "$obj/steps"
  cmp "$dir/base/steps" "$obj/steps"
  wc -l "$obj/steps"
  for suite in FuelBatchChecks FusionChecks LimbChecks FuelSessions PrimitiveChecks ResultBatchChecks; do
    ghc "${flags[@]}" -main-is "$suite" "experiments/$suite.hs" -o "$obj/trace"
    "$obj/trace" > "$obj/$suite.results"
    cmp "$dir/base/$suite.results" "$obj/$suite.results"
    wc -l "$obj/$suite.results"
  done
done
for variant in base multi long keep; do
  obj="$dir/$variant"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iexperiments -outputdir "$obj/profile" -v0 \
    -main-is ResultBatchStudy experiments/ResultBatchStudy.hs experiments/ExecutionProfile.hs -o "$obj/study"
done
measure_result_batches() {
  for variant in base multi "$1"; do
    obj="$dir/$variant"
    "${prefix[@]}" "$obj/study" > "$obj/data"
    cut -d, -f1-7 "$obj/data" > "$obj/counts"
    cmp "$dir/base/counts" "$obj/counts"
    if [[ $variant == base ]]; then echo "variant,$(head -1 "$obj/data")"; fi
    tail -n +2 "$obj/data" | sed "s/^/$variant,/"
  done
}
measure_result_batches long > "$dir/ResultBatchPrepared.csv"
measure_result_batches keep > "$dir/ResultBatchKeepPrepared.csv"
if [[ $# -gt 0 ]]; then
  mkdir -p "$1"
  cp "$dir"/ResultBatch*.csv "$1/"
fi
