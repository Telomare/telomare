module DivisionChecks (checks) where

import Backend.Arena.Workspace
import Control.Monad (forM_, unless)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (runExceptT)
import Data.Bits
import Data.STRef

-- Feed full-width banks and read all four back, including preserved inputs.
putBank :: Work s -> Bank -> Int -> Integer -> VM s ()
putBank w r limbs x = load w r limbs next (fromIntegral limbs)
  where next k = pure (fromInteger (shiftR x (64*(fromIntegral k-1))),k-1)

getBank :: Work s -> Bank -> VM s Integer
getBank w r = do
  acc <- lift (newSTRef 0)
  v <- save w r $ \x i -> do
    lift (modifySTRef' acc (+ shiftL (toInteger x) (64*fromIntegral i)))
    pure (i+1)
  small <- tiny w r
  case small of
    Just x | x < bit 63 -> pure (toInteger v)
    _ -> lift (readSTRef acc)

check :: Int -> [(Integer,Integer)] -> IO ()
check limbs inputs = do
  w <- stToIO (new (2*limbs))
  forM_ inputs $ \(a,b) -> do
    result <- stToIO $ runExceptT $ do
      putBank w A limbs a
      putBank w B limbs b
      divide w
      mapM (getBank w) [A,B,C,D]
    let (q,r) = quotRem a b
    unless (result == Right [a,b,q,r]) (fail (show (a,b,q,r,result)))
  putStrLn (show (length inputs) ++ " divisions at " ++ show (64*limbs) ++ " bits passed")

checks :: IO ()
checks = do
  let radix = bit 32
      half = radix `div` 2
      -- Trial digit radix-1, true digit radix-3.
      twice = ((half-1)*radix*radix+half*radix, half*radix+radix-1)
  check 2 (twice : [(a,b) | i <- [0..95], d <- [-1,0,1], q <- [1,2,radix-1,radix],
                           r <- [-1,0,1], let b = bit i+d, let a = b*q+r,
                           b > 0, a >= b, a < bit 128])
  forM_ [1,2,3,4,8,16] $ \limbs -> do
    let width = 64*limbs
        stream = tail (iterate (\x -> (x*6364136223846793005+1442695040888963407)
                                    `mod` bit width) 4111)
        cases = [(max a b,min a b) | (i,x,y) <- zip3 [0..19999] stream (drop 53 stream),
                  let a = setBit x (width-1),
                  let b = 1 + y `mod` (bit (1+i `mod` width)-1)]
    check limbs cases
