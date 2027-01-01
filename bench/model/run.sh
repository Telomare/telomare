#!/bin/sh
# Test the cost model in docs/performance-model.md. Needs an AMD Zen 4 or 5
# processor, Python with NumPy and SciPy, and a native compiler.
# From the repository root: CPU=4 bench/model/run.sh [WORK]
set -eu
dir=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$dir/../.." && pwd)
work=${1:-$(mktemp -d)}
python=${PYTHON:-python3}
TELOMARE=${TELOMARE:-$(cd "$root" && cabal list-bin exe:telomare)}
mkdir -p "$work"
echo "Files in $work"
cc=${CC:-cc}
"$cc" -O2 -I"$root/runtime/c" -c "$root/runtime/c/newlang_arena.c" -o "$work/runtime.o"
"$cc" -O2 -Wall -I"$root/runtime/c" -c "$dir/host.c" -o "$work/host.o"
echo label,debits,fresh,cycles,instructions,loads,stores,mispredicts,branches,fill_l2,fill_l3,fill_mem > "$work/counts.csv"
while read -r name inputs; do
  for source in "$dir/programs" "$root/bench/native" "$root/examples/surface"; do
    [ ! -e "$source/$name.tel" ] || break
  done
  "$TELOMARE" compile "$source/$name.tel" --emit obj --name prog -o "$work/$name.o" > /dev/null
  "$cc" -pthread "$work/host.o" "$work/runtime.o" "$work/$name.o" -o "$work/$name"
  trace=$work/$name.trace
  for input in $inputs; do
    label=$(echo "$name/$input" | tr , ' ')
    case $input in
      ones:*) input="[1$(printf ',1%.0s' $(seq 2 "${input#ones:}"))]" ;;
    esac
    # Only the first and smallest input is traced.
    [ -z "$trace" ] || "$work/$name" 7 "$input" "$label" "$trace"
    trace=
    taskset -c "${CPU:-0}" "$work/$name" 7 "$input" "$label" >> "$work/counts.csv"
  done
done < "$dir/programs.txt"
"$python" "$dir/fit.py" "$work/counts.csv"
echo
"$python" "$dir/report.py" "$work"
