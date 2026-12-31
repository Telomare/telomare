#!/bin/sh
# Run from the project root with a fresh output directory.
set -eu
# Stage one has to come from the embedded compiler.
unset TELOMARE_COMPILER
work=${1:?usage: self-host/rebuild.sh NEW_DIRECTORY}
cli=${TELOMARE:-telomare}
mkdir "$work"
mkdir "$work/src"
cp self-host/*.tel "$work/src/"
source_file="$work/src/BuildMain.tel"
"$cli" compile "$source_file" -o "$work/one" +RTS -A64m -M24G -K1G
rebuild() {
  "$cli" compile "$source_file" --compiler "$work/$1" --compiler-cells 260000000 \
    -o "$work/$2" +RTS -A128m -M8G -K1G
}
rebuild one two
rebuild two three
cmp "$work/one" "$work/two"
cmp "$work/two" "$work/three"
echo "Three identical compiler executables"

# Demonstrate that a source change reaches a running compiler.
cp -R "$work/src" "$work/edited-src"
source_file="$work/edited-src/BuildMain.tel"
sed -i 's/Invalid p 90 n/Invalid p 190 n/' "$work/edited-src/Ranks.tel"
rebuild three edited
check_rejection() {
  if "$cli" check test/cases/bad_loop.tel --compiler "$work/$1" 2>"$work/$1.log"; then
    echo "Unexpected acceptance by $1" >&2
    exit 1
  fi
  grep -F "($2)" "$work/$1.log"
}
check_rejection three 90
check_rejection edited 190

# Check stateful execution with both compilers. A forecast commits the
# same successor as a successful step, including after explicit resume.
for stage in two three; do
  dir="$work/$stage-build"
  "$cli" build test/cases/ok_layer_state.tel --compiler "$work/$stage" -o "$dir"
  for kind in step cost; do
    program="$dir/ok_layer_state.$kind"
    printf '2\n3\n(4, 5)\n0\n' | "$program" > "$dir/$kind"
    printf '(4, 5)\n0\n' | "$program" --state '[3,2]' > "$dir/$kind-resumed"
    tail -n 2 "$dir/$kind" | cmp - "$dir/$kind-resumed"
  done
  printf '0\n(2, 0)\n[3, 2]\n[(4, 5), 3, 2]\n' | cmp - "$dir/step"
done
cmp "$work/two-build/cost" "$work/three-build/cost"
echo "Step and forecast resume checks passed"
