module FusionChecks (main) where

import Backend.Arena.Boundary
import Backend.Arena.Machine
import BoundaryChecks (prepareTerm, sourceFor)
import Control.Monad (forM_)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Except (runExceptT)
import Core.Term
import Data.IORef
import Surface.Compile (compileFile, cStep)

-- Start fresh for each budget. Observe allocation even when the operation
-- fails. In particular the first of two paired operations may collect or
-- exhaust scratch before the instruction limit interrupts the second.
exercise :: Term -> String -> Int -> IO ()
exercise term raw bound = do
  let tape = prepareTerm term
  forM_ [OnFull,EveryAllocation] $ \mode ->
    forM_ [(2,4),(6,4),(64,1),(256,4)] $ \(capacity,width) ->
      forM_ (Nothing : map Just [0..bound]) $ \budget -> do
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
  let wide = "340282366920938463463374607431768211455"
      chain = Pair (Pair Id Id) Id
  forM_ [Pair Fst Snd,cond Fst Snd Id,cond Snd Id Fst,chain,
         Pair Zero (Pair Zero Id),cond Fst chain (Pair Id Id) >>> chain] $ \term ->
    forM_ ["0","1","(3,0)","(3,7)",wide,"(1," ++ wide ++ ")"] $ \raw ->
      exercise term raw 24
  exercise (Repeat (go chain)) "(3,1)" 32
  forM_ [("examples/gcd.surface","((0,3),(0,(55,34)))"),
         ("test/cases/ok_local_rev.surface","((0,9),(0,[1,2,3,4]))"),
         ("test/cases/ok_fib.surface","((0,1),(0,3))")] $ \(file,input) -> do
    term <- compileFile file >>= either fail (pure . cStep)
    exercise term input 180
