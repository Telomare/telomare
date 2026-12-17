{-# LANGUAGE DeriveAnyClass #-}
-- | The library of defining terms (spec 7.2, Appendix A.2).
module Core.Library
  ( Prim (..), allPrims, primName, primTerm
  , addT, monusT, mulT, ltT, eqT, divmodT
  , Code (..), compile, primChains, matchPrim, matchBranch
  , primVal
  ) where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import Data.List (sortOn, isPrefixOf)
import Numeric.Natural (Natural)

import Core.Term
import Core.Value

data Prim = PAdd | PMonus | PMul | PLt | PEq | PDivmod
  deriving (Eq, Ord, Show, Enum, Bounded, Generic, Binary)

allPrims :: [Prim]
allPrims = [minBound .. maxBound]

primName :: Prim -> String
primName p = case p of
  PAdd -> "add"; PMonus -> "monus"; PMul -> "mul"
  PLt -> "lt"; PEq -> "eq"; PDivmod -> "divmod"

primTerm :: Prim -> Term
primTerm p = case p of
  PAdd -> addT; PMonus -> monusT; PMul -> mulT
  PLt -> ltT; PEq -> eqT; PDivmod -> divmodT

addT, monusT, mulT, ltT, eqT, divmodT, dmstep :: Term
addT   = swap >>> Repeat (go suc)
monusT = swap >>> Repeat (go Snd)
mulT   = Pair Snd (Pair Fst Zero) >>> Repeat (go (Pair Fst (swap >>> addT))) >>> Snd
ltT    = swap >>> monusT >>> bool
eqT    = Pair monusT (swap >>> monusT) >>> cond Fst (cond Snd one Zero) Zero
divmodT =
  cond Snd
       (Pair Zero Fst)
       (Pair Fst (Pair Zero Id) >>> Repeat dmstep >>> Pair Fst (Snd >>> Fst))
dmstep =
  cond (Snd >>> ltT)
               (go (Pair (Fst >>> suc) (Snd >>> Pair monusT Snd)))
               (stop Id)

-- | Terms prepared for execution. With intrinsics enabled, occurrences of
-- the defining terms are replaced by 'KPrim' (7.1).
data Code
  = KZero | KFst | KSnd
  | KPair Code Code
  | KRepeat Code
  | KSeq [Code]
  | KPrim Prim
  deriving (Eq, Show)

-- | @compile intrinsics term@.
compile :: Bool -> Term -> Code
compile intr = goT . canon
  where
    goT t = case goChain (chain t) of
      [c] -> c
      cs  -> KSeq cs
    goChain [] = []
    goChain ts@(t : rest)
      | intr, Just (p, n) <- matchPrim ts
      = KPrim p : goChain (drop n ts)
      | IfZero p f g <- t = branch p f g ++ goChain rest
      | otherwise = one' t : goChain rest
    -- Keep the branch sequence flat for arena Choose recognition.
    branch p f g =
      [goT (Pair p (Pair one Id)), KRepeat (goT (stop (Pair Zero (Snd >>> g)))),
       KRepeat (goT (stop f))]
    one' t = case t of
      Zero     -> KZero
      Fst      -> KFst
      Snd      -> KSnd
      Pair a b -> KPair (goT a) (goT b)
      Repeat h -> KRepeat (goT h)
      Iter Id -> KSnd
      Iter Zero -> KRepeat (goT (stop Zero))
      Iter (IfZero Fst Id f) ->
        -- Inactive states are fixed points. Test the updated state before
        -- decrementing fuel, retaining the entire state on exit.
        goT (cond (Snd >>> Fst) Snd (Repeat (f >>> Pair Fst Id)))
      Iter f -> KRepeat (goT (go f))
      Id       -> KSeq []
      Comp _ _ -> goT t

-- | Recover both arms on the original argument only for the complete
-- conditional emitted by compile. The nonzero arm skips its saved tag.
matchBranch :: [Code] -> Maybe (Code,Code,Code,[Code])
matchBranch (KPair p (KPair (KPair KZero KZero) (KSeq [])):
             KRepeat (KPair KZero (KPair KZero g)):
             KRepeat (KPair KZero f):rest) = case g of
  KSnd -> Just (p,f,KSeq [],rest)
  KSeq (KSnd:cs) -> Just (p,f,KSeq cs,rest)
  _ -> Nothing
matchBranch _ = Nothing

-- | The defining terms as canonical chains, longest first, so that lt wins
-- over the monus inside it.
primChains :: [(Prim, [Term])]
primChains = sortOn (negate . length . snd)
               [ (p, chain (canon (primTerm p))) | p <- allPrims ]

-- | Does this chain start with a defining term? Returns its length.
matchPrim :: [Term] -> Maybe (Prim, Int)
matchPrim ts = case [ (p, length pc) | (p, pc) <- primChains, pc `isPrefixOf` ts ] of
  r : _ -> Just r
  [] -> Nothing

-- | Native meaning of each intrinsic, equal to its defining term on every
-- value (7.4a), including values that are not numerals (A.4).
primVal :: Prim -> Val -> Val
primVal p x = case p of
  PAdd    -> consZeros lb a
  PMonus  -> dropSpine lb a
  PMul    -> N (la * lb)
  PLt     -> N (if la < lb then 1 else 0)
  PEq     -> N (if la == lb then 1 else 0)
  PDivmod
    | isZero b  -> pairV zeroV a
    | otherwise -> let q = la `div` lb in pairV (N q) (dropSpine (q * lb) a)
  where
    a = fstV x
    b = sndV x
    la = spineLen a
    lb = spineLen b

consZeros :: Natural -> Val -> Val
consZeros k (N m) = N (m + k)
consZeros 0 v     = v
consZeros k v     = consZeros (k - 1) (P (N 0) v)

dropSpine :: Natural -> Val -> Val
dropSpine k (N m)   = N (if m > k then m - k else 0)
dropSpine 0 v       = v
dropSpine k (P _ b) = dropSpine (k - 1) b
