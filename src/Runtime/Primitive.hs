{-# LANGUAGE DeriveAnyClass #-}
-- | Total meanings of arithmetic on arbitrary boundary trees.
module Runtime.Primitive (Prim(..), allPrims, primName, primVal) where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import Numeric.Natural (Natural)
import Runtime.Value

data Prim = PAdd | PMonus | PMul | PLt | PEq | PDivmod
  deriving (Eq, Ord, Show, Enum, Bounded, Generic, Binary)

allPrims :: [Prim]
allPrims = [minBound .. maxBound]

primName :: Prim -> String
primName p = case p of
  PAdd -> "add"; PMonus -> "monus"; PMul -> "mul"
  PLt -> "lt"; PEq -> "eq"; PDivmod -> "divmod"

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
