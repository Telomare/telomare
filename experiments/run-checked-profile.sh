#!/usr/bin/env bash
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
dest=${1:-"$out"}
# Only the baseline and its cost-centre profile need the full planner.
mkdir -p "$out/original/Backend/Arena" "$dest"
cp arena/Backend/Arena/Planner.hs "$out/original/Backend/Arena/"
patch -sfR -p1 -F0 -d "$out/original" < experiments/CheckedPair.patch
flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial -rtsopts -v0)
src=(-isrc -iarena -iapp -iexperiments)
ghc "${flags[@]}" -i"$out/original" "${src[@]}" -outputdir "$out/base" app/Main.hs -o "$out/current"
ghc "${flags[@]}" "${src[@]}" -outputdir "$out/base" app/Main.hs -o "$out/pair"
ghc "${flags[@]}" "${src[@]}" -outputdir "$out/base" -main-is PlannerStudy experiments/PlannerStudy.hs -o "$out/planner"
"$out/planner" > "$out/planner.csv"
diff -u <(cut -d, -f1,2 experiments/CheckedStudy.csv) "$out/planner.csv"
ghc "${flags[@]}" -threaded "${src[@]}" -outputdir "$out/base" experiments/CheckedStudy.hs -o "$out/check"
"$out/check" +RTS -N2 > "$out/check.csv"
cmp experiments/CheckedStudy.csv "$out/check.csv"
ln -s "$out/pair" "$out/newlang"
PATH="$out:$PATH"
runghc -XGHC2021 test/cli/Main.hs
# Profile the original CLI separately. Cost-centre instrumentation changes
# allocation and inlining, so use uninstrumented builds for comparisons.
ghc "${flags[@]}" -prof -fexternal-interpreter -fprof-auto-top -i"$out/original" "${src[@]}" \
    -outputdir "$out/prof" app/Main.hs -o "$out/profcli"
"${PYTHON:-python3}" experiments/CheckedProfile.py "$out"
if [[ $# -gt 0 ]]; then
  cp "$out"/Checked{Profile,Centres}.csv "$dest/"
else
  cat "$out"/Checked{Profile,Centres}.csv
fi
