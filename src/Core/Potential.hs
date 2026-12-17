-- | Prove that moving a node between two spines preserves their total
-- length. Inspect the actual loop entry, continuation and exit code.
module Core.Potential (Side(..), Destination(..), Transfer(..), transfer) where

import Core.Library (Code(..))

data Side = OnLeft | OnRight deriving (Eq,Show)
data Destination = Whole | InField Side deriving (Eq,Show)
data Transfer = Counted Side | Guarded Side Destination deriving (Eq,Show)

-- Rest and Acc stand for the exact incoming source tail and accumulator.
-- A lost head is harmless, but an unknown tail or flag cannot prove a move.
data Value = Nil | Rest | Acc | Cons Value Value | Unknown

run :: Code -> Value -> Value
run KZero _ = Nil
run KFst (Cons l _) = l
run KSnd (Cons _ r) = r
run KFst Nil = Nil
run KSnd Nil = Nil
run (KPair a b) v = Cons (run a v) (run b v)
run (KSeq cs) v = foldl' (flip run) v cs
-- A one-shot loop implements a branch. Only take a path with a known test.
run (KRepeat (KPair KZero _)) (Cons Nil seed) = seed
run (KRepeat (KPair KZero f)) (Cons Cons{} seed) = run f seed
run _ _ = Unknown

payload :: Side -> Value -> Value -> Value
payload OnLeft src dst = Cons src dst
payload OnRight src dst = Cons dst src

moves :: Side -> Code -> Bool
moves side body = case run body (payload side (Cons Unknown Rest) Acc) of
  Cons Cons{} (Cons Rest (Cons _ Acc)) -> side == OnLeft
  Cons Cons{} (Cons (Cons _ Acc) Rest) -> side == OnRight
  _ -> False

-- The counted case requires a pair seed (checked by the caller). Each
-- back edge shortens its source and fuel together. One extra fuel node
-- in the guarded case guarantees a final call on the empty source.
transfer :: Code -> Code -> Maybe Transfer
transfer (KPair fuel (KSeq [])) body
  | fuel == KFst, moves OnLeft body = Just (Counted OnLeft)
  | fuel == KSnd, moves OnRight body = Just (Counted OnRight)
transfer (KPair (KPair _ src) (KPair a b)) body
  | src == a, moves OnLeft body = exit OnLeft
  | src == b, moves OnRight body = exit OnRight
  where
    exit side = case run body (payload side Nil Acc) of
      Cons Nil Acc -> Just (Guarded side Whole)
      Cons Nil (Cons Acc Nil) -> Just (Guarded side (InField OnLeft))
      Cons Nil (Cons Nil Acc) -> Just (Guarded side (InField OnRight))
      _ -> Nothing
transfer _ _ = Nothing
