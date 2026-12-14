module LimbStudy (main) where

import Core.Term (Term(..), (>>>))
import Core.Value
import qualified DivisionStudy
import qualified Main as Profile

main :: IO ()
main = do
  DivisionStudy.main
  -- The loop flag is the old state, which counts down independently of
  -- fuel. All cases take 190 back edges followed by the same exit.
  let loop = Snd >>> Pair Fst (Pair Snd Fst >>> Repeat (Pair Id Snd) >>> Fst)
      run name fuel = Profile.study name loop (N 190) (N fuel)
  run "immediate" 1000
  run "limbs3" (2^(131::Int))
  run "limbs16" (2^(1023::Int))
