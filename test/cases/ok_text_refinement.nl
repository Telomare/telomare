-- input: 65
-- output: 65
-- input: 200
-- output: 63

safeAscii :: Nat -> Char
safeAscii n = if n < 128 then n else 63

checkText :: Text -> Nat
checkText _ = 1

step (_, (s, i)) =
  let c = if Nat i then safeAscii i else 63
  in if checkText "hi!" then (s, c) else (s, 0)
