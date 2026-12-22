module DispatchFamilies (families) where

import Core.Library (allPrims,primTerm)
import Core.Term
import Core.Value
import Data.Bits (bit)

-- Driver lengths are deliberately small. Vary flags independently of
-- the carried state, and include captured values and nested loop joins.
families :: [(String,[Term],[Val])]
families =
  [ ("branch",[Pair a (cond p b c) >>> Pair Snd Fst |
      a <- atoms, p <- [Id,Fst,Snd], b <- atoms, c <- atoms, b /= c],small)
  , ("repeat",[Repeat (Pair flag update) |
      flag <- [Zero,one,Id,Fst,Snd], update <- updates],drivers)
  , ("nested",[Repeat (Pair flag (Pair (natT k) Id >>> Repeat (go update))) |
      k <- [0,1,3], flag <- [one,Fst,Snd], update <- updates],drivers)
  , ("join",[Repeat (cond p (stop a) (go b)) |
      p <- [Fst,Snd], a <- atoms,b <- updates],drivers)
  , ("primitive",[Pair Id (primTerm p) >>> cond Fst a Snd |
      p <- allPrims,a <- updates], operands)
  , ("wide-back",[Repeat (Pair Fst update) |
      update <- [Pair Zero Id,Pair Zero Snd,Zero]],
      [pairV (N (bit k+j-1)) (pairV (N 1) (N (bit 128))) |
       k <- [63,64,128,192],j <- [0..2]]) ]
  where
    atoms = [Zero,one,Id,Fst,Snd]
    updates = atoms ++ [suc,Pair one Id,swap,cond Fst Snd suc]
    small = map N [0,1,2,5] ++ [pairV (N 1) zeroV,listV [N 2,N 0,N 1]]
    drivers = [pairV fuel x | fuel <- map N [0,1,2,5] ++ [listV [N 1,N 2]],x <- small]
    operands = [pairV l r | l <- small ++ [N (bit 64-1),N (bit 128),listV [N 3,N (bit 128)]],
                             r <- map N [0,1,3]]
