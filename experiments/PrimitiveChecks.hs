module PrimitiveChecks (main) where

import Backend.Arena.Machine
import BoundaryChecks (prepareTerm)
import Control.Monad (forM_,unless)
import Core.Library
import Core.Value
import Data.Bits (bit)

-- Include compressed operands and products on either side of each
-- representation boundary. Compare failure statistics across builds too.
main :: IO ()
main = do
  let nums = map N ([0,1,2,3,7] ++ [bit i-1+d | i <- [31,32,62,63,64,127], d <- [0,1,2]])
      mixed = [pairV (N 3) (N n) | n <- [0,3,bit 63-1,bit 64]]
      values = nums ++ mixed
  forM_ allPrims $ \op -> do
    let tape = prepareTerm (primTerm op)
    forM_ [pairV x y | x <- values, y <- values] $ \input ->
      forM_ [OnFull,EveryAllocation] $ \mode ->
        forM_ [(1,0),(2,1),(3,2),(7,3),(24,4)] $ \(cells,width) -> do
          let row@((result,_),_) = executeFlat mode cells width (fuelSlots tape) tape input
          case result of
            Right value -> unless (value == primVal op input) (fail (show (op,input,value)))
            Left _ -> pure ()
          print row
