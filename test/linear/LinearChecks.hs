-- Independent exhaustive oracle on bounded integer boxes.
module Main (main) where

import Control.Monad (forM_, replicateM, unless)
import Surface.Linear

type Row = ([Integer], Integer)

evalRow :: [Integer] -> Row -> Integer
evalRow xs (as,c) = c + sum (zipWith (*) as xs)

linear :: Row -> Lin
linear (as,c) = foldl ladd (lconst c) (zipWith lscale as (map lvar [0..]))

-- Include a mix of exact equations, narrow strips and independent rows.
system :: Int -> Integer -> [Row]
system n seed = extra ++ take count rows
  where
    count = 1 + fromIntegral (seed `mod` 5)
    randoms = drop 1 (iterate (\z -> (48271*z) `mod` 2147483647) seed)
    generate (r:rs) = (map (\x -> x `mod` 15 - 7) cs, r `mod` 41 - 20) : generate more
      where (cs,more) = splitAt n rs
    generate [] = []
    rows = generate randoms
    extra = case rows of
      (as,c):_ | seed `mod` 3 /= 0 -> [(map negate as, seed `mod` 3 - 1 - c)]
      _ -> []

check :: Bool -> [Lin] -> IO ()
check expected rows = unless (unsat rows == expected) (fail (show (expected,rows)))

main :: IO ()
main = do
  forM_ [1..4] $ \n -> do
    let hi = 4
        box = replicateM n [0..hi]
        upper = [lsub (lconst hi) (lvar i) | i <- [0..n-1]]
    forM_ [1..5000] $ \seed -> do
      let rows = system n seed
          witness xs = all ((>= 0) . evalRow xs) rows
      check (not (any witness box)) (upper ++ map linear rows)
    putStrLn ("5000 systems passed in dimension " ++ show n)
  -- Coefficients and witnesses larger than machine words, no box.
  let k = 2^(100 :: Int)
      x = lvar 0
      y = lvar 1
      equation l = [l,lscale (-1) l]
      value = ladd (lscale k x) (lscale (k+1) y)
  check True (equation (lsub value (lconst (k*k-k-1))))
  check False (equation (lsub value (lconst (k*k-k))))
  check True [lsub value (lconst (k-2)), lsub (lconst (k-1)) value]
  check False [lsub value (lconst (k-2)), lsub (lconst k) value]
  check True (lsub (lconst 30) x : [lsub x (lconst i) | i <- [0..500]])
  check False [lsub x (lconst i) | i <- [0..500]]
  putStrLn "Large coefficients and long constraint lists passed"
  -- A wide gap below the first positive value. A direct coordinate bound
  -- forces both variables to zero without walking 2^98 slack values.
  check True [lsub value (lconst (k `div` 4)), lsub (lconst (k `div` 2)) value]
  putStrLn "Wide integer gap passed"
  -- Expand known product atoms symbolically. An unknown or a product
  -- beyond the expansion budget must never count as proof of equality.
  let products = [((ladd x y,lsub x y),2), ((x,x),3), ((y,y),4)]
      difference = lsub (lvar 2) (lsub (lvar 3) (lvar 4))
      towers = [((lvar i,lvar i),i+1) | i <- [0..20]]
  unless (polynomialZero products difference &&
          not (polynomialZero products (ladd difference x)) &&
          not (polynomialZero towers (lvar 21)))
    (fail "polynomial normalization")
