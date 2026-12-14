{-# LANGUAGE RecordWildCards #-}
-- Arena dispatch v1 arithmetic charging rule shared by forecasting and checked prediction.
module Backend.Arena.ArithmeticRule (Operand(..), Result(..), charge) where

import Core.Library (Prim(..))
import Numeric.Natural (Natural)

data Operand = Operand { prefix :: !Natural, spine :: !Natural, wordsNeeded :: !Natural }

-- The numeric field is consulted only on a numeric branch for addition
-- and division. Monus supplies zero for a retained ordinary suffix. Division
-- additionally needs the quotient and numeric remainder of a pair.
data Result = Result
  { resultRoot :: !Natural, ordinary :: !Natural, numeric :: !Natural
  , quotient :: !Natural, remainder :: !Natural }

-- Return fresh cells, words per bank and extra work. Multiplication
-- writes across two banks, so only its inputs constrain the bank width.
{-# INLINE charge #-}
charge :: Prim -> Natural -> Operand -> Operand -> Result -> (Natural, Natural, Natural)
charge op inputRoot left right Result{..} = (cells, w, 2 * scans + arithmetic)
  where
    w = maximum (1 : inputRoot : wordsNeeded left : wordsNeeded right : [resultRoot | op /= PMul])
    d = 2 * w
    arithmetic = case op of
      PMul -> d * d
      PDivmod -> 32 * d * d
      _ -> d
    scans = prefix left + prefix right
    cells = case op of
      PAdd -> if prefix left == 0 then numeric else spine right
      PMonus -> numeric
      PMul -> numeric
      PDivmod -> if ordinary == 0 then numeric else 1 + quotient + remainder
      PLt -> 0
      PEq -> 0
