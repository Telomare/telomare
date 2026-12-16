-- Use the execution profiler's burst timer, excluding parsing and reset.
module DivisionPath (main) where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Control.Monad
import Control.Monad.ST (stToIO)
import Core.Eval (evalWith)
import Core.Library (compile)
import Core.Value
import Data.IORef
import Data.List (intercalate)
import Main (bench, checked, reader)
import Surface.Compile (compileFile,cStep)

main :: IO ()
main = forM_ [256,1024 :: Int] $ \bits ->
  forM_ [("sum","examples/sumlist.surface",32),("product","experiments/DivisionProduct.surface",8),
         ("mixed","experiments/DivisionMixed.surface",32)] $ \(name,path,n) -> do
    term <- compileFile path >>= either fail (pure . cStep)
    let tape = M.flatten (M.prepare (G.lower G.Branch (compile True term)))
        input = listV [N (2^bits - 1 - i * 7919) | i <- [1..n]]
        arg = pairV (pairV (N (nodeCount zeroV)) (N (nodeCount input))) (pairV zeroV input)
        expected = showVal (evalWith True term arg)
        limits = B.Limits 65536 256 1048576 65536 1048576
    src <- reader (showVal arg)
    (heap,x) <- checked $ do
      h <- B.vm (M.startBoundary M.OnFull 65536 256 tape) >>= B.st . M.limitSweeps
      (v,_,_) <- B.parse h limits src
      pure (h,v)
    let reset = stToIO $ M.reclaim heap [x] >> M.beginStep heap
        dispatch = checked (B.vm (M.dispatchWithin (Just 2000000) tape heap x))
    reset
    (result,stats,_) <- dispatch
    output <- newIORef []
    _ <- checked (B.writeValue heap limits result (\c -> modifyIORef' output (c:)))
    actual <- reverse <$> readIORef output
    unless (actual == expected) (fail name)
    let fresh = M.pairCells stats + M.limbCells stats
        burst = max 1 (8192 `div` fresh)
    times <- bench burst reset (void dispatch)
    totals <- stToIO (M.counters heap)
    unless (M.collections totals == 0 && M.pairCells totals + M.limbCells totals == burst*fresh)
      (fail (name ++ " unexpected collection"))
    putStrLn (intercalate "," ([name,show bits] ++ times))
