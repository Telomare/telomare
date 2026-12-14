module ArithmeticChecks (checks) where

import qualified Backend.Arena.Cost as C
import Control.Monad (unless)
import Core.Library (Prim(..), primVal)
import Core.Value
import Data.Bits (bit)

-- Hand-calculated (fresh cells, bank words, extra work). In particular,
-- a compressed input can be wider than the two logical operands.
checks :: IO ()
checks = do
  let wide = N (bit 64)
      tree = pairV (N 3) (N 2)
      test op v expected = do
        let C.Charge a b c = C.primitive op v (primVal op v)
        unless ((a,b,c) == expected) $ fail ("Arithmetic charge mismatch " ++ show (op,v,expected,(a,b,c)))
  test PAdd (pairV (N (bit 64-1)) (N 1)) (2,2,4)
  test PAdd (pairV tree (N 3)) (3,1,4)
  test PMonus (pairV tree zeroV) (0,1,4)
  test PMul (pairV wide wide) (3,2,16)
  test PLt wide (0,2,4)
  test PEq (pairV tree tree) (0,1,6)
  test PDivmod (pairV wide zeroV) (2,2,512)
  test PDivmod (pairV wide (N 1)) (3,2,512)
  test PDivmod (pairV tree (N 4)) (1,1,130)
