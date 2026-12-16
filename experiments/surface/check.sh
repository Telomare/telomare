#!/usr/bin/env bash
# Run every standalone surface study against the current checkout.
set -euo pipefail
if (( $# > 1 )); then
  echo "usage: $0 [--published]" >&2
  exit 2
fi
case "${1:-}" in
  "") fusion=() ;;
  --published) fusion=(--published) ;;
  *) echo "usage: $0 [--published]" >&2; exit 2 ;;
esac
cd "$(dirname "$0")/../.."
root="$PWD"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# Three early studies run result/bin/newlang. Give them a private build
# without changing the user's Nix result link or writing into src/.
mkdir -p "$work"/{result/bin,build}
for dir in lib src examples experiments test; do
  ln -s "$root/$dir" "$work/$dir"
done
flags=(-Wall -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind)
study=(-isrc -iexperiments/surface -iexperiments/surface/structure -Werror "${flags[@]}")
echo "Building the current CLI"
ghc -v0 -O1 -threaded -isrc -iapp "${flags[@]}" -outputdir "$work/build" \
  -o "$work/result/bin/newlang" app/Main.hs
cd "$work"
count=0
for driver in experiments/surface/{structure/Main,Infer,Contracts,Check*}.hs; do
  echo "Running $driver"
  if [[ $driver == */CheckFusion.hs ]]; then
    ghc -v0 -O1 "${study[@]}" -outputdir "$work/fusion" -o "$work/check-fusion" "$driver"
    "$work/check-fusion" "${fusion[@]}"
  elif [[ $driver == */CheckDefaults.hs ]]; then
    # Each comparison runs the verifier and generates both predictors.
    ghc -v0 -O1 "${study[@]}" -outputdir "$work/defaults" -o "$work/check-defaults" "$driver"
    "$work/check-defaults"
  else
    runghc "${study[@]}" "$driver"
  fi
  count=$((count+1))
done
echo "Passed $count surface study drivers${fusion[*]:+ including published predictors}."
