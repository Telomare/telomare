{-# LANGUAGE RecordWildCards #-}
-- Arena dispatch v1 charging rule. A builder can bind intermediate widths
-- once in generated core, while the native interpretation uses Identity.
module Backend.Arena.ArithmeticRule
  ( Ops(..), Operand(..), Result(..), rule, native ) where

import Control.Monad (foldM)
import Core.Library (Prim(..))
import Data.Functor.Identity
import Numeric.Natural

data Ops m n = Ops
  { zero, one :: n, successor :: n -> n
  , add, mul, high :: n -> n -> n
  , ifZero :: n -> n -> n -> n
  , literal :: Natural -> m n, bindOnce :: n -> m n }

-- Supply both logical length and width so native and portable callers
-- retain their own efficient limb counts.
data Operand n = Operand { prefix :: n, spine :: n, wordsNeeded :: n }

-- The numeric field is consulted only on a numeric branch for addition
-- and division. Monus supplies zero for a retained ordinary suffix. Division
-- additionally needs the quotient and numeric remainder of a pair.
data Result n = Result { resultRoot :: n, ordinary :: n, numeric :: n, quotient :: n, remainder :: n }

-- Return fresh cells, words per bank and extra work. Multiplication
-- writes across two banks, so only its inputs constrain the bank width.
{-# INLINE rule #-}
rule :: Monad m => Ops m n -> Prim -> n -> Operand n -> Operand n
     -> Result n -> m (n,n,n)
rule Ops{..} op inputRoot left right Result{..} = do
  let widths = [inputRoot,wordsNeeded left,wordsNeeded right] ++ [resultRoot | op /= PMul]
  w <- foldM (\acc n -> bindOnce (high n acc)) one widths
  d <- bindOnce (add w w)
  arithmetic <- case op of
    PMul -> pure (mul d d)
    PDivmod -> do k <- literal 32
                  pure (mul k (mul d d))
    _ -> pure d
  let scans = add (prefix left) (prefix right)
      cells = case op of
        PAdd -> ifZero (prefix left) numeric (spine right)
        PMonus -> numeric
        PMul -> numeric
        PDivmod -> ifZero ordinary numeric (successor (add quotient remainder))
        PLt -> zero
        PEq -> zero
  pure (cells,w,add (add scans scans) arithmetic)

{-# INLINE native #-}
native :: Prim -> Natural -> Operand Natural -> Operand Natural
       -> Result Natural -> (Natural,Natural,Natural)
native op rx left right result =
  runIdentity (rule ops op rx left right result)
  where ops = Ops 0 1 (+1) (+) (*) max (\x a b -> if x == 0 then a else b) pure pure
