#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
baseline() {
  # Only the comparison build needs the two independent dispatchers.
  mkdir -p "$tmp/Backend/Arena"
  cp arena/Backend/Arena/Machine.hs "$tmp/Backend/Arena/"
  cp arena/Backend/Arena/Prediction.hs "$tmp/WorkspacePrediction.hs"
  patch -sfR -F0 -p1 -d "$tmp" < experiments/SharedDispatch.patch
}
flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
       -isrc -iarena -itest/arena -iexperiments -rtsopts -v0)
case ${1:-check} in
  check)
    ghc "${flags[@]}" -outputdir "$tmp/test" test/arena/Main.hs -o "$tmp/check"
    "$tmp/check"
    ;;
  profile)
    baseline
    ghc -i"$tmp" "${flags[@]}" -outputdir "$tmp/orig" experiments/ExecutionProfile.hs -o "$tmp/base"
    ghc "${flags[@]}" -outputdir "$tmp/obj" experiments/ExecutionProfile.hs -o "$tmp/shared"
    echo 'variant,round,program,session_cells,instructions,dispatch_pairs,dispatch_limbs,session_collections,session_swept,digits_ns,digits_bytes,flat_ns,flat_bytes,session_ns,session_bytes'
    for round in 1 2 3 4; do
      variants=(base shared)
      if ((round % 2 == 0)); then variants=(shared base); fi
      for v in "${variants[@]}"; do
        "$tmp/$v" > "$tmp/$v.csv"
        tail -n+2 "$tmp/$v.csv" | sed "s/^/$v,$round,/"
      done
      diff -u <(cut -d, -f1-7 "$tmp/base.csv") <(cut -d, -f1-7 "$tmp/shared.csv")
    done
    ;;
  generated)
    baseline
    experiments/run-admission-study.sh --workspace --generated "$tmp"
    ;;
  workspace)
    experiments/run-admission-study.sh --workspace
    ;;
  stress)
    experiments/run-admission-study.sh --workspace stress +RTS -K128k -RTS
    ;;
  *) echo "expected check, profile, generated, workspace or stress" >&2; exit 2 ;;
esac
