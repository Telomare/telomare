module ReuseChecks (checks, main) where

import Backend.Arena.Machine
import MachineChecks (build)
import Control.Monad (forM_, unless)
import Core.Eval (evalWith)
import Core.Library
import Core.Term
import Core.Value
import Data.Bits (bit)

main :: IO ()
main = runChecks print

checks :: IO ()
checks = runChecks (const (pure ()))

runChecks :: (((Either Failure Val,Stats),Int) -> IO ()) -> IO ()
runChecks record = do
  let -- Keep both the next operands and an alias of the original input.
      advance = Pair Snd (divmodT >>> Snd)
      hold = Pair advance Id
      -- A comparison can overwrite both operand banks. A wide tail
      -- borrows only A. The partial matches vary one address at a time.
      between op = hold >>> Pair (Snd >>> op) Fst >>> Snd >>> divmodT
      cases = [advance >>> divmodT, advance >>> advance >>> divmodT,
               advance >>> advance >>> advance >>> divmodT,
               between eqT, between mulT, between (Snd >>> Snd),
               hold >>> Pair (Fst >>> Fst) (Snd >>> Fst) >>> divmodT,
               hold >>> Pair (Snd >>> Fst) (Fst >>> Snd) >>> divmodT]
      inputs n = let a = bit (64*n-5) + 17
                     b = bit (64*n-6) + 11
                 in [pairV (N x) (N y) | (x,y) <- [(13*a+5*b,8*a+3*b),
                     (a,b), (a,a), (a,a+1), (a*a+b,a), (a,a-1)]]
  forM_ cases $ \term -> do
    let plan = build (compile True term)
        tape = flatten plan
    forM_ [2,3,5,8] $ \n -> forM_ (inputs n) $ \x -> do
      let expected = evalWith True term x
      forM_ [n-1,n,2*n] $ \width ->
        forM_ [2*n..9*n+5] $ \cells -> do
          let row@(actual@(result,_),_) = executeFlat OnFull cells width (fuelSlots tape) tape x
              -- EveryAllocation invalidates the weak division cache on every
              -- allocation, exercising the full reload path against rotation.
              ((forced,_),_) = executeFlat EveryAllocation cells width (fuelSlots tape) tape x
          unless (result == forced) $
            fail (show (term,x,cells,width,forced,actual))
          case result of
            Right v -> unless (v == expected) (fail (show (x,term,v,expected)))
            Left _ -> pure ()
          record row
