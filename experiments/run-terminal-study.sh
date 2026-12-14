#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
run() { experiments/run-admission-study.sh --terminal "$tmp" "$@"; }
case ${1:-check} in
  check)
    run HybridAdmissionStudy native > "$tmp/results"
    diff -u <(cut -d, -f1,3-6,8-9 experiments/HybridAdmissionStudy.csv) \
            <(cut -d, -f1,3-6,8-9 "$tmp/results")
    awk -F, 'NR>1 && ($2!="native" || $7!=0) { exit 1 }' "$tmp/results"
    cat "$tmp/results"
    ;;
  generated)
    cp experiments/BlockPrediction.hs "$tmp/"
    patch -sfR -F0 -p1 -d "$tmp" < experiments/TerminalStage.patch
    run TerminalStudy > "$tmp/results"
    awk -F, 'NR>1 {
      if ($2!="native" || $7!=0) exit 1
      split($1,a,"/")
      key=a[1] "," a[2]
      n[key]++
      sub(/-[0-9]+$/, "", $1)
      if (!seen[$1]++) terms[key]++
    } END { for (key in n) print key "," terms[key] "," n[key] }' "$tmp/results" | LC_ALL=C sort > "$tmp/counts"
    echo 'family,stage,terms,records'
    cat "$tmp/counts"
    ;;
  profile) run TerminalProfile +RTS -T ;;
  *) echo "expected check, generated or profile" >&2; exit 2 ;;
esac
