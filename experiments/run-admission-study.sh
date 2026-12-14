#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
src=arena/Backend/Arena
dst=$out/Backend/Arena
mkdir -p "$dst"
# Only the diagnostic meters and study observations need a private build.
sed -e '/^  , Pause/i\  , activeRange, readNum, readMeter, Meter(Ticks), Jump(..)' \
    -e 's/ReverseBD deriving/ReverseBD | Ticks deriving/' \
    -e 's/drive !remaining !pc = stepWith/drive !remaining !pc = lift (adjust a Ticks (+1)) >> stepWith/' \
    "$src/Machine.hs" > "$dst/Machine.hs"
sed 's/(Session,Step/(Session(..),Step/' "$src/Session.hs" > "$dst/Session.hs"
main=AdmissionStudy
if [ "${1:-}" = --terminal ]; then
  main=$3
  if [ "$main" = TerminalStudy ]; then
    sed 's/module BlockPrediction/module OriginalBlock/' "$2/BlockPrediction.hs" > "$out/OriginalBlock.hs"
  fi
  shift 3
fi
if [ "${1:-}" = --hybrid ]; then main=HybridAdmissionStudy; shift; fi
if [ "${1:-}" = --direct ] || [ "${1:-}" = --direct-bit ] || [ "${1:-}" = --workspace ]; then
  mode=$1
  main=DirectStudy
  if [ "$1" = --workspace ]; then main=PredictionMemory; fi
  shift
  if [ "${1:-}" = --generated ]; then
    main=SharedDispatchStudy
    sed "s/module Backend.Arena.Machine/module BaselineMachine/" "$2/Backend/Arena/Machine.hs" > "$out/BaselineMachine.hs"
    sed "s/module Backend.Arena.Prediction/module BaselineWorkspace/" "$2/WorkspacePrediction.hs" > "$out/BaselineWorkspace.hs"
    shift 2
  fi
  if [ "${1:-}" = --arithmetic ]; then
    shift
    if [ "$main" != SharedDispatchStudy ]; then
      main=ArithmeticStudy
      cp "$1"/Original*.hs test/arena/ArithmeticChecks.hs "$out/"
      shift
    fi
  elif [ "$mode" != --direct-bit ]; then
    # Experimental limb count. Only the native estimator uses Cost.hs.
    sed -e '/^import Data.Array.ST/a import Data.Bits (shiftR)' \
        -e '/^limbs n |/,/^        | otherwise/c\
limbs n | n < 2^(63::Int) = 0\
        | otherwise = count 0 n\
  where count !k 0 = k\
        count !k v = count (k+1) (shiftR v 64)' \
        "$src/Cost.hs" > "$dst/Cost.hs"
  fi
  # Avoid instrumentation overhead in the timed predictor.
  sed -i "s/lift (adjust a Ticks (+1)) >> step/step/" "$dst/Machine.hs"
fi
ghc -rtsopts -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -i"$out" -isrc -iarena -iexperiments -outputdir "$out/build" -v0 \
    -main-is "$main" "experiments/$main.hs" -o "$out/study"
"$out/study" "$@"
