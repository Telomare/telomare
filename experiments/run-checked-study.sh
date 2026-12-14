#!/usr/bin/env bash
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
flags=(-threaded -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind
       -Wno-x-partial -isrc -iarena -iexperiments -outputdir "$out/build" -v0)
case ${1:-check} in
  planner)
    ghc "${flags[@]}" -main-is PlannerStudy experiments/PlannerStudy.hs -o "$out/planner"
    "$out/planner"
    ;;
  check)
    ghc "${flags[@]}" experiments/CheckedStudy.hs -o "$out/check"
    "$out/check" +RTS -N2
    ;;
  arena)
    ghc "${flags[@]}" -itest/arena test/arena/Main.hs -o "$out/arena"
    "$out/arena"
    ;;
  *) echo "expected check, planner or arena" >&2; exit 2 ;;
esac
