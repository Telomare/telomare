module LimbChecks (main) where

import Backend.Arena.Machine
import BoundaryChecks (prepareTerm)
import Control.Monad (forM_,unless)
import Core.Eval (evalWith)
import Core.Library (divmodT)
import Core.Term (Term(..))
import Core.Value
import Data.Bits (bit)

-- Compare complete outcomes, including failed allocations and forced
-- collections. Independently verify successful results against digits.
main :: IO ()
main = do
  let exercise term input n = do
        let expected = evalWith True term input
            flat = prepareTerm term
        forM_ [OnFull,EveryAllocation] $ \mode ->
          forM_ [0,n-1,n,n+1] $ \width ->
            forM_ [n-1,n,2*n-1,2*n,4*n+8] $ \cells -> do
              let row@((result,_),_) = executeFlat mode cells width (fuelSlots flat) flat input
              case result of
                Right v -> unless (v == expected) (fail (show (input,term,v,expected)))
                Left _ -> pure ()
              print row
  forM_ [1..16] $ \n -> do
    let base = bit (64*n)
        loop = Repeat (Pair Id Snd)
    forM_ [base-1,base,base+1,base+bit 63,base*3,base+base `div` 2,bit (64*n-1)] $ \x -> do
      exercise Snd (N x) n
      exercise loop (pairV (N x) (N 4)) n
      forM_ [1,3,x-1,x,x+1] $ \y ->
        exercise divmodT (pairV (N x) (N y)) n
    -- Remainder sharing must still work for an ordinary prefix.
    let xs = pairV (N 11) (pairV (N 22) (N (base-2)))
    exercise divmodT (pairV xs (N 2)) n
    exercise divmodT (pairV xs (N (base-1))) n
