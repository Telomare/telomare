module FuelBatchChecks (main) where

import Backend.Arena.Boundary
import Backend.Arena.Machine
import BoundaryChecks (prepareTerm, sourceFor)
import Control.Monad (forM_)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Except (runExceptT)
import Core.Term
import Data.IORef
import Core.Library (mulT)

exercise :: Term -> String -> Int -> IO ()
exercise term raw bound = do
  let tape = prepareTerm term
  forM_ [OnFull,EveryAllocation] $ \mode ->
    forM_ [(6,4),(8,4),(10,4),(13,4),(17,4),(64,2),(128,16)] $ \(capacity,width) ->
      forM_ (Nothing : Just maxBound : map Just [0..bound]) $ \budget -> do
        let limits = Limits capacity width 4096 128 4096
        source <- sourceFor raw
        heap <- stToIO (runExceptT (startBoundary mode capacity width tape)) >>= either (fail . show) pure
        text <- newIORef []
        result <- runExceptT $ do
          (x,_,_) <- parse heap limits source
          (v,_,depth) <- vm (dispatchWithin budget tape heap x)
          output <- writeValue heap limits v (\c -> modifyIORef' text (c:))
          pure (v,depth,output)
        stats <- stToIO (counters heap)
        output <- reverse <$> readIORef text
        print (instructionCount tape,budget,result,stats,output)

main :: IO ()
main = do
  let countdown = Repeat (Pair Id Snd)
      power :: Int -> Integer
      power = (2^)
      input a b = "(" ++ a ++ "," ++ b ++ ")"
      nested = Repeat (Pair Snd (Pair Fst (Pair Fst Snd >>> countdown)))
      -- Save an alias of the input across the loop and observe it after exit.
      alias = Pair countdown Fst
  forM_ [power 63, power 64, power 64+1, power 65, power 128-1,
         power 129, power 192+1, power 193+7, power 1024-1] $ \n -> do
    let wide = show n
    exercise alias (input wide "9") 38
    exercise countdown (input (input "1" wide) "8") 33
    exercise nested (input wide (input wide "5")) 48
  -- The product can exceed the width of A even though the factors fit.
  let square = Fst >>> Pair Id Id >>> mulT
  exercise (Pair square Snd >>> countdown) (input (show (power 128-1)) "3") 32
