#!/usr/bin/env bash
set -euo pipefail
source experiments/rotation-sources.sh
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
python=${PYTHON:-python3}
export PYTHONDONTWRITEBYTECODE=1
unset WIDE_REPEAT
prefix=()
if [[ -n ${DIVISION_CPU:-} ]]; then prefix=(taskset -c "$DIVISION_CPU"); fi

for variant in rotate base; do
  obj="$dir/$variant"
  stage_rotation_sources "$variant" "$obj"
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0)
  ghc "${flags[@]}" -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
done
for variant in split probePath; do
  obj="$dir/$variant"
  mkdir -p "$obj/Backend/Arena"
  cp "$dir/rotate/Backend/Arena/"{Machine,Workspace}.hs "$obj/Backend/Arena/"
  patch -sf -p2 --fuzz=0 -d "$obj" < experiments/DivisionPath-split.patch
  if [[ $variant == probePath ]]; then
    patch -sf -p2 --fuzz=0 -d "$obj" < experiments/DivisionPath-probe.patch
  fi
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0 -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
done
obj="$dir/work"
mkdir -p "$obj/Backend/Arena"
cp "$dir/base/Backend/Arena/Machine.hs" "$dir/rotate/Backend/Arena/Workspace.hs" "$obj/Backend/Arena/"
ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
  -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0 -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
for variant in base split; do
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
for variant in base rotate split probePath; do
  obj="$dir/$variant"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0 -outputdir "$obj/cli" \
    -main-is DivisionPath experiments/ExecutionProfile.hs experiments/DivisionPath.hs -o "$obj/micro"
done
(
  echo 'round,position,engine,program,bits,ns,bytes'
  names=(base rotate split plain clear reuse)
  for ((i=0;i<6;i++)); do
    for ((j=0;j<6;j++)); do
      name=${names[(i+j)%6]}
      binary=$name
      case $name in plain|clear|reuse) binary=probePath;; esac
      DIVISION_PATH=$name "${prefix[@]}" "$dir/$binary/micro" | sed "s/^/$i,$j,$name,/"
    done
  done
) > "$dir/DivisionPathDispatch.csv"
"${prefix[@]}" "$python" experiments/DivisionPath.py "$dir" > "$dir/DivisionPathCLI.csv"
"${prefix[@]}" "$python" experiments/DivisionPath.py "$dir" --discard > "$dir/DivisionPathDiscard.csv"
"${prefix[@]}" "$python" experiments/DivisionPath.py "$dir" --discard --workspace > "$dir/DivisionPathWork.csv"
for panel in CLI Dispatch Discard Work; do
  out="$dir/DivisionPath$panel"
  "$python" experiments/DivisionPath.py --summary < "$out.csv" | tee "${out}Summary.csv"
done
if [[ $# -gt 0 ]]; then
  mkdir -p "$1"
  cp "$dir"/DivisionPath*.csv "$1/"
fi
