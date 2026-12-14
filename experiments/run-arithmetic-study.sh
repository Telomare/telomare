#!/usr/bin/env bash
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
base=$out/base
mkdir -p "$base/Backend/Arena"
# Only the comparison build needs the three independent formulas.
cp arena/Backend/Arena/Cost.hs "$base/Backend/Arena/"
cp experiments/BlockPrediction.hs "$base/"
cp arena/Backend/Arena/Prediction.hs "$base/WorkspacePrediction.hs"
patch -sfR -F0 -p1 -d "$base" < experiments/ArithmeticRule.patch
if [[ ${1:-} == generated ]]; then
  # Hold the integrated dispatcher fixed while comparing the charging rules.
  cp arena/Backend/Arena/Machine.hs "$base/Backend/Arena/"
  experiments/run-admission-study.sh --workspace --generated "$base" --arithmetic
else
  sed 's/module Backend.Arena.Cost/module OriginalCost/' "$base/Backend/Arena/Cost.hs" > "$out/OriginalCost.hs"
  sed 's/module Backend.Arena.Prediction/module OriginalWorkspace/' "$base/WorkspacePrediction.hs" > "$out/OriginalWorkspace.hs"
  sed 's/module BlockPrediction/module OriginalBlock/' "$base/BlockPrediction.hs" > "$out/OriginalBlock.hs"
  sed -e 's/module ArenaReport/module OriginalReport/' -e 's/import qualified BlockPrediction/import qualified OriginalBlock/' experiments/ArenaReport.hs > "$out/OriginalReport.hs"
  experiments/run-admission-study.sh --workspace --arithmetic "$out" "$@"
fi
