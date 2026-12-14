module ResultBatchChecks (main) where

import Backend.Arena.Machine
import BoundaryChecks (prepareTerm)
import Control.Monad (forM_, unless)
import Core.Library
import Core.Value
import Data.Bits (bit)

-- Force odd and even digit counts, full-width products, and two wide
-- divmod outputs. Sweep across the point where only the remainder fits.
main :: IO ()
main = forM_ [2,3,4,8,16] $ \n -> do
  let a = bit (64*n) - 1
      b = bit (64*n-32) + 1
      cases = [(PAdd,a,1), (PAdd,b,b), (PMonus,a,b), (PMonus,b,1),
               (PMul,a,a), (PMul,b,b), (PDivmod,a*b+b-1,b),
               (PDivmod,a*a+a-1,a), (PDivmod,a,3)]
  forM_ cases $ \(op,x,y) -> do
    let input = pairV (N x) (N y)
        tape = prepareTerm (primTerm op)
    forM_ [OnFull,EveryAllocation] $ \mode ->
      forM_ [n-1,n,2*n-1,2*n] $ \width ->
        forM_ [n..6*n+3] $ \cells -> do
          let row@((result,_),_) = executeFlat mode cells width (fuelSlots tape) tape input
          case result of
            Right value -> unless (value == primVal op input) (fail (show (op,input,value)))
            Left _ -> pure ()
          print row
