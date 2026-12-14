module ScratchChecks (checks) where

import Backend.Arena.Machine
import MachineChecks (build)
import Control.Monad (forM_,unless)
import Core.Eval
import Core.Library
import Core.Term
import Core.Value
import Data.Bits
import Numeric.Natural
import System.IO

-- Exercise the flat dispatcher with exactly the same bank limit as
-- the recursive oracle, including interruptions during arithmetic.
runBoth :: Mode -> Int -> Plan -> Val -> Either Failure Val
runBoth mode width plan =
  let flat = flatten plan
      depth = fuelSlots flat
      dispatch = executeFlat mode 64 width depth flat
  in \x ->
    let reference = executeWithScratch mode 64 width plan x
        (actual,peak) = dispatch x
    in if actual == reference && peak <= depth then fst actual
       else error (show (width,x,reference,actual,peak))

-- Include all-ones carries, alternating payloads and values either side
-- of the immediate tag and the half-limb and whole-limb boundaries.
numbers :: [Natural]
numbers = [0,1,2,3] ++ [k | b <- [31,32,63,64,65,95,96,127,128,129,192,255,256],
                            let p = bit b, k <- [p-1,p,p+1,p `div` 3]]
          ++ take 24 (iterate (\x -> (x*6364136223846793005+1442695040888963407)
                          `mod` bit 257) 4111)

checks :: IO ()
checks = do
  let big = bit 128
      compressed = map N numbers
      mixed = [pairV (N 3) (N k) | k <- [0,7,bit 63-1,bit 64-1,big+5]]
           ++ [pairV (N 0) (pairV (N 1) (N (bit 63-1)))]
      inputs = compressed ++ mixed
      pairs op = [pairV x y | x <- inputs,y <- inputs,
                   op /= PAdd || ordinarySafe x y]
      ordinarySafe (N _) _ = True
      ordinarySafe _ y = spineLen y < 10
  forM_ allPrims $ \op -> do
    let executeOp = runBoth EveryAllocation 6 (build (compile True (primTerm op)))
    forM_ (pairs op) $ \x -> do
      let got = executeOp x
      unless (got == Right (primVal op x)) (fail (show (op,x,got,primVal op x)))
  hPutStrLn stderr (show (sum (map (length . pairs) allPrims)) ++ " primitive comparisons passed")
  let expect width term x wanted = forM_ [OnFull,EveryAllocation] $ \mode -> do
        let got = runBoth mode width (build (compile True term)) x
        unless (got == wanted) (fail (show (term,x,width,got,wanted)))
      maxWord = bit 64-1
      full = pairV (N maxWord) (N maxWord)
      mixedSum = pairV (N (bit 63-1)) (last mixed)
  expect (-1) Id zeroV (Left InvalidCapacity)
  expect 0 addT (pairV (N 3) (N 4)) (Right (N 7))
  expect 0 Snd (N big) (Left ScratchExhausted)
  -- Borrow through all low limbs, including a disappearing leading one.
  -- Even a result that fits a narrower bank needs the whole input first.
  expect 1 Snd (N (bit 63)) (Right (N (bit 63-1)))
  forM_ [1..15] $ \n -> do
    let power = bit (64*n)
    expect n Snd (N power) (Left ScratchExhausted)
    forM_ [power, power+1, 3*power] $ \v -> do
      expect (n+1) Snd (N v) (Right (N (v-1)))
      expect (n+1) (Snd >>> suc) (N v) (Right (N v))
  expect 1 addT mixedSum (Left ScratchExhausted)
  expect 2 addT mixedSum (Right (N (bit 64)))
  expect 1 suc (N maxWord) (Left ScratchExhausted)
  expect 2 suc (N maxWord) (Right (N (bit 64)))
  expect 1 mulT full (Right (N (maxWord*maxWord)))
  expect 1 addT full (Left ScratchExhausted)
  expect 2 addT full (Right (N (maxWord+maxWord)))
  expect 1 divmodT full (Right (pairV (N 1) zeroV))
  expect 1 mulT (pairV (N big) (N 1)) (Left ScratchExhausted)
  -- Reuse banks across operations, including when C temporarily overlaps D.
  let t = mulT >>> Pair Id (natT 3) >>> divmodT >>> Pair Fst Snd >>> addT
  expect 2 t full (Right (run (compile True t) full))
  forM_ [0,1,2,3,4] $ \width -> do
    let plan = build (compile True divmodT)
        x = pairV (N (big+5)) (N (bit 65-1))
        got = runBoth OnFull width plan x
    unless (got == if width < 3 then Left ScratchExhausted else Right (primVal PDivmod x))
      (fail (show (width,got)))
  hPutStrLn stderr "Scratch boundaries and bank reuse passed"
