#!/usr/bin/env bash
set -euo pipefail
source experiments/rotation-sources.sh
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
python=${PYTHON:-python3}
export PYTHONDONTWRITEBYTECODE=1
unset WIDE_REPEAT
prefix=()
if [[ -n ${REUSE_CPU:-} ]]; then prefix=(taskset -c "$REUSE_CPU"); fi

for variant in rotate copy base; do
  obj="$dir/$variant"
  stage_rotation_sources "$variant" "$obj"
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0)
  ghc "${flags[@]}" -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
done
obj="$dir/cold"
mkdir -p "$obj/Backend/Arena"
cp "$dir/rotate/Backend/Arena/"{Machine,Workspace}.hs "$obj/Backend/Arena/"
sed -i 's/setMeter a Divisor (address r)/setMeter a Divisor 0/' "$obj/Backend/Arena/Machine.hs"
ghc -XGHC2021 -O1 -Wno-x-partial -isrc -i"$obj" -iarena -iapp -v0 -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
for variant in base rotate copy; do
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
  for suite in FuelBatchChecks FusionChecks LimbChecks FuelSessions PrimitiveChecks ResultBatchChecks ReuseChecks; do
    src="experiments/$suite.hs"
    if [[ $suite == ReuseChecks ]]; then src="test/arena/$suite.hs"; fi
    ghc "${flags[@]}" -main-is "$suite" "$src" -o "$obj/trace"
    "$obj/trace" > "$obj/$suite.results"
    cmp "$dir/base/$suite.results" "$obj/$suite.results"
    wc -l "$obj/$suite.results"
  done
done
for variant in rotate copy; do
  obj="$dir/$variant"
  probe="$obj/probe"
  mkdir -p "$probe/Backend/Arena"
  if [[ $variant == rotate ]]; then
    verify='when hit (verifyBank a x l >> verifyBank a y r)'
    before='^  unless hit'
  else
    verify='when hit (verifyBank a B l >> verifyBank a D r)'
    before='^  if hit then W.restore'
  fi
  sed -e '/^import Control.Monad.ST/a import Debug.Trace (traceShow)' \
    -e '/^           | Passes /s/ deriving/ | Eligible | Hits deriving/' \
    -e "/$before/i\\  lift (adjust a Eligible (+1))\n  when hit (lift (adjust a Hits (+1)))\n  $verify" \
    -e '/^  dst <- dispatchWith a tape limit$/a\  totals <- lift ((,) <$> readMeter a Eligible <*> readMeter a Hits)\n  traceShow totals (pure ())' \
    "$obj/Backend/Arena/Machine.hs" > "$probe/Backend/Arena/Machine.hs"
  cat experiments/ReuseProbe.inc >> "$probe/Backend/Arena/Machine.hs"
  ghc -XGHC2021 -O1 -Wno-x-partial -isrc -i"$probe" -i"$obj" -iarena -iapp \
      -outputdir "$probe/build" app/Main.hs -o "$probe/check" -v0
done
"$python" experiments/Reuse.py "$dir" --coverage | tee "$dir/ReuseCoverage.csv"
for name in GCD Cold Sum Exact GCDRepeat SumRepeat; do
  args=()
  case $name in
    Cold) args=(--cold --repeat);;
    Sum) args=(--sums);;
    SumRepeat) args=(--sums --repeat);;
    Exact) args=(--cold --exact);;
    GCDRepeat) args=(--repeat);;
  esac
  out="$dir/Reuse$name"
  "${prefix[@]}" "$python" experiments/Reuse.py "$dir" "${args[@]}" > "$out.csv"
  "$python" experiments/Reuse.py --summary "${args[@]}" < "$out.csv" | tee "${out}Summary.csv"
done
"$python" experiments/Reuse.py "$dir" --allocated | tee "$dir/ReuseAllocated.csv"
if [[ $# -gt 0 ]]; then
  mkdir -p "$1"
  cp "$dir"/Reuse*.csv "$1/"
fi
