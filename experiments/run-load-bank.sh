#!/usr/bin/env bash
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
variants=(base slide flip strict direct)
for variant in "${variants[@]}"; do
  obj="$dir/$variant"
  mkdir -p "$obj/Backend/Arena"
  if [[ $variant != base ]]; then
    cp arena/Backend/Arena/{Machine,Workspace}.hs "$obj/Backend/Arena/"
    patch -sf -p2 --fuzz=0 -d "$obj" < "experiments/LoadBank-$variant.patch"
  fi
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0)
  ghc "${flags[@]}" -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
done
for variant in "${variants[@]}"; do
  obj="$dir/$variant"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -outputdir "$obj/obj" -v0 \
    -main-is LoadBankStudy experiments/LoadBankStudy.hs experiments/ExecutionProfile.hs -o "$obj/study"
done
python=${PYTHON:-python3}
export PYTHONDONTWRITEBYTECODE=1
prefix=()
if [[ -n ${LOAD_CPU:-} ]]; then prefix=(taskset -c "$LOAD_CPU"); fi
measure_loads() {
  for variant in "$@"; do
    obj="$dir/$variant"
    "${prefix[@]}" "$obj/study" > "$obj/data"
    if [[ $variant == base ]]; then echo "variant,$(head -1 "$obj/data")"; fi
    tail -n +2 "$obj/data" | sed "s/^/$variant,/"
  done
}
measure_loads base slide flip strict direct > "$dir/LoadBankStudy.csv"
measure_loads base direct strict flip slide > "$dir/LoadBankRepeat.csv"
for trial in LoadBankGCD LoadBankSum LoadBankGCDRepeat; do
  extra=()
  if [[ $trial == *Repeat ]]; then extra=(--repeat); fi
  if [[ $trial == *Sum ]]; then extra=(--sums); fi
  "${prefix[@]}" "$python" experiments/LoadBank.py "$dir" "${extra[@]}" > "$dir/$trial.csv"
  "$python" experiments/LoadBank.py --summary < "$dir/$trial.csv" | tee "$dir/${trial}Summary.csv"
done
for variant in "${variants[@]}"; do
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
check_scratch() {
  echo "variant,refusal,prior_after_failure,retry"
  for variant in base slide flip strict direct; do
    obj="$dir/$variant"
    # Use the same wide loader called by Machine.loadBank in each build.
    if [[ $variant == slide || $variant == flip ]]; then
      sed 's/load w A 2 next/loadChain w A next/' experiments/LoadBankChecks.hs > "$obj/LoadBankChecks.hs"
    else
      cp experiments/LoadBankChecks.hs "$obj/"
    fi
    ghc -XGHC2021 -O1 -Wall -Werror -i"$obj" -iarena -outputdir "$obj/scratch" -v0 \
      -main-is LoadBankChecks "$obj/LoadBankChecks.hs" -o "$obj/scratch-test"
    "$obj/scratch-test" | sed "s/^(/$variant,/;s/)$//"
  done
}
check_scratch > "$dir/LoadBankScratch.csv"
for variant in base strict direct slide flip; do
  obj=$dir/$variant
  mkdir -p "$obj/dump/Backend/Arena"
  cp arena/Backend/Arena/{Workspace,Machine}.hs "$obj/dump/Backend/Arena/"
  if [[ $variant != base ]]; then
    patch -sf -p2 --fuzz=0 -d "$obj/dump" < "experiments/LoadBank-$variant.patch"
  fi
  ghc -XGHC2021 -O1 -Wno-x-partial -isrc -i"$obj/dump" -iarena -outputdir "$obj/dump/obj" \
    -ddump-stg-final -ddump-to-file -dsuppress-all -v0 "$obj/dump/Backend/Arena/Machine.hs"
done
show_workers() {
  ghc --version
  for variant in base strict direct; do
    f="$dir/$variant/dump/Backend/Arena/Machine.dump-stg-final"
    echo "=== $variant ==="
    worker='$wloadBank'
    if ! grep -Fq "$worker =" "$f"; then
      worker=$(grep -A2 '^loadBank =' "$f" | tail -1 | awk '{print $1}')
    fi
    awk -v label="$worker" '$1 == label && $2 == "=" {on=1}
      /^$/ {on=0}
      on {sub(/^ +/,""); sub(/ +$/,"")}
      on && (/^\$w(go|count).* =$/ || /I#! \[/ || /W64#! \[/) {print}
      on && /^\\j \[.*void_.*\]/ {print}' "$f"
  done
}
show_workers > "$dir/LoadBankSTG.txt"
if [[ $# -gt 0 ]]; then
  mkdir -p "$1"
  cp "$dir"/LoadBank*.csv "$dir/LoadBankSTG.txt" "$1/"
fi
