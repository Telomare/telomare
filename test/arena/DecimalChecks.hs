module DecimalChecks (checks, main) where

import Backend.Arena.Boundary
import Backend.Arena.Machine
import BoundaryChecks (prepareTerm, stream)
import Control.Monad (forM_, unless)
import Core.Term (Term(Id))
import Data.IORef

-- The study also compares complete reports across builds.
main :: IO ()
main = runChecks print

checks :: IO ()
checks = runChecks (const (pure ()))

runChecks :: ((Either Failure Report,Int,String) -> IO ()) -> IO ()
runChecks record = do
  let flat = prepareTerm Id
      capture w inputLimit outputLimit raw readCount expected = do
        source <- newIORef raw
        sink <- newIORef []
        let next = do
              xs <- readIORef source
              case xs of
                [] -> pure Nothing
                c:cs -> writeIORef source cs >> pure (Just c)
            limits = Limits 128 w inputLimit 64 outputLimit
        result <- stream EveryAllocation limits flat next (\c -> modifyIORef' sink (c:))
        remaining <- readIORef source
        text <- reverse <$> readIORef sink
        case result of
          Left _ -> unless (null text) (fail "partial output")
          Right report -> unless (length text == emitted report) (fail "length")
        unless (fmap (const text) result == expected && remaining == drop readCount raw)
          (fail (show (limits,raw,expected,readCount,result,remaining,text)))
        record (result,length remaining,text)
      exact w raw expected = do
        let n = length expected
            len = length raw
        capture w len n raw len (Right expected)
        capture w len (n-1) raw len (Left OutputLimit)
        capture w (len-1) n raw len (Left InputLimit)
      p :: Int -> Integer
      p = (2^)
  forM_ [1..16] $ \w -> do
    let limit = p (64*w)
        digits = length (show limit)
    forM_ [limit-1,limit,limit+1,limit*1000000000] $ \x -> do
      let str = show x
          len = length str
          -- All overflowing samples first reach the limit at digit
          -- 'digits'. An earlier byte limit wins on the same character.
          reject n budget raw
            | n < digits = capture w n budget raw (n+1) (Left InputLimit)
            | x >= limit = capture w n budget raw digits (Left ScratchExhausted)
            | otherwise = capture w n budget raw (len+1)
                            (Left (if n == len then InputLimit else InvalidSyntax))
      if x < limit then exact w str str else do
        reject len len str
        reject len (len-1) str
        reject (len-1) len str
      forM_ [digits-1 .. digits+2] $ \n -> reject n 4096 (str ++ "!?")
  forM_ ([p i+d | i <- [62..66] ++ [95..97], d <- [-1,0,1]] ++
         [10^k+d | k <- [19..160::Int], d <- [-1,0,1]]) $ \x -> do
    let str = show x
    exact 16 ("000" ++ str) str
    -- The tail [0] encodes the numeral 1.
    exact 16 ("[" ++ str ++ ",0]") ("(" ++ str ++ ", 1)")
    exact 16 ("(" ++ str ++ ",7)") ("(" ++ str ++ ", 7)")
