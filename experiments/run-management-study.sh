#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
src=arena/Backend/Arena
dst=$out/Backend/Arena
mkdir -p "$dst"
# Trace the actual Deferred path in a private build. Each clear is logged
# separately, even the clears inside boundary collections.
sed -e 's/, Pause(..), instrument/, Event(..), events, note, activeRange, Pause(..), instrument/' \
    -e 's/, probe ::/, events :: !(STRef s [Event]), probe ::/' \
    -e 's/pure Nothing <\*> pure Nothing$/pure Nothing <*> newSTRef [] <*> pure Nothing/' \
    -e '/^    newArray (1,upper)/i\    note a (Memo upper)' \
    -e '/^clearMarks a = do/{n;a\  note a (Clear upper)
    }' "$src/Machine.hs" > "$dst/Machine.hs"
cat >> "$dst/Machine.hs" <<'HS'

data Event = GC Pause | Clear Int | Memo Int | Buffer Int deriving Show

note :: Arena s -> Event -> ST s ()
note a e = modifySTRef' (events a) (e:)
HS
sed -e '/^  buf <- st (newArray (0,capacity/i\  st (note a (Buffer capacity))' \
    -e '/^  buf <- st (newArray (0,20/i\  st (note a (Buffer (20*bankWords limits)))' \
    "$src/Boundary.hs" > "$dst/Boundary.hs"
sed 's/(Session,Step/(Session(..),Step/' "$src/Session.hs" > "$dst/Session.hs"
main=ManagementStudy
if [ "${1:-}" = --reservations ]; then main=ReservationStudy; shift; fi
ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -i"$out" -isrc -iarena -iexperiments -outputdir "$out/build" -v0 \
    -main-is "$main" "experiments/$main.hs" -o "$out/study"
"$out/study" "$@"
