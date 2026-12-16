module CellStudy (main) where

import Core.Term (Term(..), (>>>))
import Core.Value
import qualified Main as Profile

main :: IO ()
main = do
  Profile.main
  let p :: Int -> Integer
      p = (2^)
      fib = 0 : 1 : zipWith (+) fib (tail fib)
      gcdCase name x y = Profile.sourceCase name "examples/gcd.surface" zeroV
                            (pairV (N (fromInteger x)) (N (fromInteger y)))
      loop = Snd >>> Pair Fst (Pair Snd Fst >>> Repeat (Pair Id Snd) >>> Fst)
  gcdCase "gcdMixed" (p 192-1234567) (p 127+76543)
  gcdCase "gcdFib" (fib !! 191) (fib !! 190)
  Profile.study "limbs3" loop (N 190) (N (fromInteger (p 131)))
