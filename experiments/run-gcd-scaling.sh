#!/usr/bin/env bash
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
python=${PYTHON:-python3}
export PYTHONDONTWRITEBYTECODE=1
# Reconstruct the pre-integration baseline in the temporary build tree.
mkdir -p "$dir/orig/Backend/Arena"
cp arena/Backend/Arena/{Machine,Workspace}.hs "$dir/orig/Backend/Arena/"
patch -sfR -p2 --fuzz=0 -d "$dir/orig" < experiments/FuelBatch-bounded.patch
ghc -O1 -prof -fprof-auto-top -fexternal-interpreter -rtsopts -Wno-x-partial \
  -isrc -i"$dir/orig" -iarena -iapp -outputdir "$dir" app/Main.hs -o "$dir/app" -v0
results=${1:-$dir}
mkdir -p "$results"
"$python" experiments/GCDScaling.py profile "$dir" > "$dir/GCDScaling.csv"
for variant in base capped; do
  obj="$dir/$variant"
  mkdir -p "$obj/Backend/Arena"
  cp "$dir/orig/Backend/Arena/"*.hs "$obj/Backend/Arena/"
  if [[ $variant == capped ]]; then
    # Diagnostic for this bounded workload only. Changes arena resource use.
    sed 's/^          save d fuel$/          save d (if fuel >= limbTag then pairTag-1 else fuel)/' \
      "$dir/orig/Backend/Arena/Machine.hs" > "$obj/Backend/Arena/Machine.hs"
    grep -q 'save d (if fuel' "$obj/Backend/Arena/Machine.hs"
  fi
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iapp -outputdir "$obj" app/Main.hs -o "$obj/check" -v0
done
prefix=()
if [[ -n ${SCALING_CPU:-} ]]; then prefix=(taskset -c "$SCALING_CPU"); fi
"${prefix[@]}" "$python" experiments/GCDScaling.py compare "$dir" > "$dir/GCDFuelCLI.csv"
for variant in base capped; do
  obj="$dir/$variant"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iexperiments -outputdir "$obj/prepared" -v0 \
    -main-is GCDPrepared experiments/GCDPrepared.hs experiments/ExecutionProfile.hs -o "$obj/study"
  "$obj/study" < "$dir/cases" > "$dir/$variant.csv"
done
obj="$dir/capped"
ghc -O1 -prof -fprof-auto-top -fexternal-interpreter -rtsopts -Wno-x-partial \
  -isrc -i"$obj" -iarena -iapp -outputdir "$obj/prof" app/Main.hs -o "$obj/app" -v0
"$python" experiments/GCDScaling.py profile "$obj" > "$dir/GCDScalingCapped.csv"
"$python" experiments/GCDScaling.py summarize "$dir"
if [[ $# -gt 0 ]]; then cp "$dir"/GCD*.csv "$results/"; fi
