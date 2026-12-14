-- | Independent interpreter. No matching on derived control forms.
module Literal (plain) where

import Core.Term
import Core.Value

plain :: Term -> Val -> Val
plain t x = case t of
  Id -> x
  Zero -> zeroV
  Fst -> fstV x
  Snd -> sndV x
  Pair a b -> pairV (plain a x) (plain b x)
  Comp a b -> plain b (plain a x)
  Iter f -> walk (fstV x) (sndV x)
    where walk n s | isZero n = s
                   | otherwise = walk (sndV n) (plain f s)
