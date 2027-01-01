#!/bin/sh
# Find where a compiler stops selecting fields. The table has no such point. Needs a WORK directory from run.sh.
# bench/model/cliff.sh WORK [LENGTH...]
set -eu
work=$1
shift
[ $# -gt 0 ] || set -- 200 240 245 300
root=$(cd "$(dirname "$0")/../.." && pwd)
TELOMARE=${TELOMARE:-$(cd "$root" && cabal list-bin exe:telomare)}
for k in "$@"; do
  calls=$(printf 'change 1 (%.0s' $(seq "$k")) close=$(printf ')%.0s' $(seq "$k"))
  cat > "$work/Chain.tel" <<TEL
fib 0 = 1
fib 1 = 1
fib n = fib (n-1) + fib (n-2)
stats 0 = (1,1)
stats k = let p = stats (k-1) in (fst p+1,snd p+fib k)
use 0 p = fst p
use k p = use (k-1) p
change 0 p = (fst p+2,snd p+1)
change k p = change (k-1) p
step (_, (s,i)) = let n = readNat 0 i in (s,use 2 (${calls}stats n$close))
TEL
  "$TELOMARE" compile "$work/Chain.tel" --emit obj --name prog -o "$work/Chain.o" > /dev/null
  "${CC:-cc}" -pthread "$work/host.o" "$work/runtime.o" "$work/Chain.o" -o "$work/Chain"
  "$work/Chain" 7 20 "$k" | awk -F, '{print $1 " calls: " $2 " debits"}'
done
