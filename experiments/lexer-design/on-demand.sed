/^data Point/d
/^code (Point/c\code x = x
/^identifier (Point/c\identifier c = let k = classify c in (k > 0 && k < 4) || c == 95 || c == 39
/^member (Point/c\member (c:_) = let k = classify c in k == 1 || k == 2
/^startsUpper (Point/c\startsUpper (c:_) = classify c == 1
s/List Point/List Nat/g
s/Point \([0-9x]*\) _/\1/g
s/advance l col (Point c k) xs =/advance l col c xs =\n  let k = classify c in/
s/Point c k/c/g
/^rawTokens source =/,$d
