#!/usr/bin/env bash
# Launch the installed build once per batch and compare every output byte.
set -euo pipefail
exe=$(cabal list-bin --offline exe:newlang)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
modes=(reference digits arena arena128)
run_batch() {
  local mode=$1
  local args=(--backend interpreter --model "$mode")
  if [[ $mode == arena ]]; then args=(--backend arena); fi
  if [[ $mode == arena128 ]]; then args=(--backend arena --parse-slots 128); fi
  "$exe" stream "$src" "${args[@]}" < "$tmp/input" > "$tmp/$mode"
}
measure() {
  local name=$1 src=$2 n=$3 value=$4 mode round idx start end
  awk -v n="$n" -v x="$value" 'BEGIN { for(i=0;i<n;i++)print x }' > "$tmp/input"
  for mode in "${modes[@]}"; do run_batch "$mode"; done
  test "$(wc -l < "$tmp/reference")" -eq "$n"
  cp "$tmp/reference" "$tmp/expected"
  for round in {0..7}; do
    for idx in {0..3}; do
      mode=${modes[(round+idx)%4]}
      start=$(date +%s%N)
      run_batch "$mode"
      end=$(date +%s%N)
      cmp "$tmp/expected" "$tmp/$mode"
      echo "$name,$n,$round,$mode,$((end-start))"
    done
  done
}
echo program,records,round,engine,elapsed_ns
measure counter examples/counter.surface 30000 1
measure gcd examples/gcd.surface 1500 '(55,34)'
measure sum examples/sumlist.surface 3000 "[$(seq -s, 1 16)]"
measure reverse test/cases/ok_local_rev.surface 2000 "[$(seq -s, 1 64)]"
measure fib test/cases/ok_fib.surface 1000 7
