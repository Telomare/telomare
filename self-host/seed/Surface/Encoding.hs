module Surface.Encoding (constructorBody, constructorPat) where

import Numeric.Natural (Natural)
import Surface.Syntax

-- Values and patterns use the same right-nested sum of products.
constructorBody :: Pos -> Int -> Int -> [String] -> Expr
constructorBody p i n xs = inject (EPair . ENat) i n
  (if null xs then ENat 0 else foldr1 EPair (map (EVar p) xs))

inject :: (Natural -> a -> a) -> Int -> Int -> a -> a
inject tag i count x
  | count == 1 = x
  | i == 0 = tag 0 x
  | otherwise = tag 1 (inject tag (i-1) (count-1) x)

constructorPat :: Int -> Int -> [Pat] -> Pat
constructorPat i n ps =
  inject (\tag -> PPair (PNat tag)) i n
    (if null ps then PNat 0 else foldr1 PPair ps)
