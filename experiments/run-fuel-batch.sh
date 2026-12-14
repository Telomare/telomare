#!/usr/bin/env bash
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
python=${PYTHON:-python3}
export PYTHONDONTWRITEBYTECODE=1
# Reconstruct the pre-integration baseline in the temporary build tree.
mkdir -p "$dir/orig/Backend/Arena"
cp arena/Backend/Arena/{Machine,Workspace}.hs "$dir/orig/Backend/Arena/"
# This study predates both shared dispatch and division rotation.
cp arena/Backend/Arena/Prediction.hs "$dir/orig/WorkspacePrediction.hs"
patch -sfR -p1 --fuzz=0 -d "$dir/orig" < experiments/SharedDispatch.patch
patch -sfR -p2 --fuzz=0 -d "$dir/orig" < experiments/Reuse-rotate.patch
patch -sfR -p2 --fuzz=0 -d "$dir/orig" < experiments/FuelBatch-bounded.patch
prefix=()
if [[ -n ${FUEL_CPU:-} ]]; then prefix=(taskset -c "$FUEL_CPU"); fi
for variant in exact bounded base; do
  obj="$dir/$variant"
  mkdir -p "$obj/Backend/Arena"
  cp "$dir/orig/Backend/Arena/"*.hs "$obj/Backend/Arena/"
  if [[ $variant != base ]]; then
    patch -sf -p2 --fuzz=0 -d "$obj" < "experiments/FuelBatch-$variant.patch"
  fi
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0)
  ghc "${flags[@]}" -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
done
for trial in FuelBatch FuelBatchRepeat; do
  extra=()
  if [[ $trial == FuelBatchRepeat ]]; then extra=(--repeat); fi
  "${prefix[@]}" "$python" experiments/FuelBatch.py "$dir" "${extra[@]}" > "$dir/$trial.csv"
  "$python" experiments/FuelBatch.py --summary < "$dir/$trial.csv" | tee "$dir/${trial}Summary.csv"
done
for variant in base exact bounded; do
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
  for suite in FuelBatchChecks FusionChecks LimbChecks FuelSessions; do
    ghc "${flags[@]}" -main-is "$suite" "experiments/$suite.hs" -o "$obj/trace"
    "$obj/trace" > "$obj/$suite.results"
    cmp "$dir/base/$suite.results" "$obj/$suite.results"
    wc -l "$obj/$suite.results"
  done
done
obj="$dir/capped"
mkdir -p "$obj/Backend/Arena"
cp "$dir/orig/Backend/Arena/Workspace.hs" "$obj/Backend/Arena/"
sed 's/^          save d fuel$/          save d (if fuel >= limbTag then pairTag-1 else fuel)/' \
  "$dir/orig/Backend/Arena/Machine.hs" > "$obj/Backend/Arena/Machine.hs"
ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
  -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0 -outputdir "$obj/tests" \
  -main-is FuelBatchChecks experiments/FuelBatchChecks.hs -o "$obj/trace"
"$obj/trace" > "$obj/FuelBatchChecks.results"
"$python" experiments/FuelBatch.py --control "$dir" | tee "$dir/FuelBatchControl.csv"
if [[ $# -gt 0 ]]; then
  mkdir -p "$1"
  cp "$dir"/FuelBatch*.csv "$1/"
fi
