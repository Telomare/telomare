#!/usr/bin/env bash
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cabal build --offline -v0 lib:newlang >&2
build() {
  cabal exec --offline -- ghc -package newlang -XGHC2021 -O1 -Wall -Werror \
    -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial -i"$1" -v0 \
    -outputdir "$out/$2-obj" "$1/Main.hs" -o "$out/$2"
}
build app newlang
case ${1:-check} in
  check)
    PATH="$out:$PATH" runghc -XGHC2021 test/cli/Main.hs
    ;;
  stream|--help) "$out/newlang" "$@" ;;
  profile)
    # Only the historical comparison needs the pre-integration executable.
    mkdir -p "$out/app"
    cp app/{Options,ArenaHost,TerminalHost,ParallelHost,Main}.hs "$out/app/"
    patch -sfR -F0 -p1 -d "$out" < experiments/CheckedCLI.patch
    build "$out/app" original
    echo 'program,records,round,variant,elapsed_ns'
    for program in counter gcd sumlist; do
      case $program in
        counter) record=1 ;;
        gcd) record='(55,34)' ;;
        sumlist) record='[1,2,3,4,5,6,7,8]' ;;
      esac
      file=examples/$program.surface
      for records in 1 20000; do
        awk -v n="$records" -v r="$record" 'BEGIN {for(i=0;i<n;i++) print r}' > "$out/input"
        for round in 0 1 2 3 4 5 6; do
          case $((round % 3)) in
            0) order=(original ordinary checked) ;;
            1) order=(ordinary checked original) ;;
            2) order=(checked original ordinary) ;;
          esac
          for variant in "${order[@]}"; do
            exe="$out/newlang"
            args=(stream "$file" --backend arena)
            case $variant in
              original) exe="$out/original" ;;
              checked) args+=(--checked --max-work 1000000 --max-space 1048576 --array-bytes 16777216) ;;
            esac
            start=$(date +%s%N)
            "$exe" "${args[@]}" < "$out/input" > "$out/$variant.txt"
            elapsed=$(( $(date +%s%N) - start ))
            if ((round)); then echo "$program,$records,$round,$variant,$elapsed"; fi
          done
          cmp "$out/original.txt" "$out/ordinary.txt"
          cmp "$out/original.txt" "$out/checked.txt"
        done
      done
    done
    ;;
  *) echo "expected check, profile, stream or --help" >&2; exit 2 ;;
esac
