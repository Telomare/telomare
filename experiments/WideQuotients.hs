module Main where

import Data.Bits
import Numeric.Natural

-- Replay Euclid on numeric inputs. Count only operations that reach the
-- wide path and have a positive quotient.
counts :: Natural -> Natural -> (Int,Int,Int)
counts _ 0 = (0,0,0)
counts a b
  | a < b = counts b a
  | a < bit 63 = (0,0,0)
  | otherwise =
      let (q,r) = quotRem a b
          (n,u,h) = counts b r
          top v = if v < bit 32 then (1::Int,v)
                  else let (k,t) = top (shiftR v 32) in (k+1,t)
          (i,x) = top a
          (j,y) = top b
          hit = i == j && x < 2*y
      in if hit && q /= 1 then error "invalid shortcut"
         else (n+1,u+fromEnum (q == 1),h+fromEnum hit)

main :: IO ()
main = do
  let report name pairs = do
        let rows = map (uncurry counts) pairs
            totals = [sum [f row | row <- rows] | f <- [\(a,_,_) -> a,\(_,b,_) -> b,\(_,_,c) -> c]]
        putStrLn (name ++ concatMap ((',' :) . show) (length pairs : totals))
      fib = 0 : 1 : zipWith (+) fib (drop 1 fib)
      samples :: Int -> [(Natural,Natural)]
      samples width =
        let stream = drop 1 (iterate (\x -> (6364136223846793005*x+1442695040888963407) `mod` bit 64) 12345)
            pack xs = foldl (\a b -> shiftL a 64 + b) 0 xs
            groups xs = let (ys,zs) = splitAt (width `div` 64) xs in pack ys : groups zs
            pairs (a:b:xs) = (a,b):pairs xs
            pairs _ = []
        in take 1000 (pairs (groups stream))
  putStrLn "program,inputs,wide_positive,quotient_one,certified"
  report "gcdWide" [(bit 128-1,bit 64+1)]
  report "gcdMixed" [(bit 192-1234567,bit 127+76543)]
  report "gcdFib" [(fib !! 191,fib !! 190)]
  mapM_ (\n -> report ("sample" ++ show n) (samples n)) [128,256,512]
