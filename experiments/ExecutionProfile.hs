module Main where

import qualified ArenaPrediction as P
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import Control.Exception (evaluate)
import Control.Monad
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Except (runExceptT)
import Core.Eval (evalWith)
import Core.Library (compile)
import Core.Term (Term(..), (>>>), go, one)
import Core.Value
import Data.IORef
import Data.List (intercalate,sort)
import GHC.Conc (getAllocationCounter)
import Surface.Compile (compileFile,cStep)
import System.CPUTime
import System.IO
import System.Mem (performGC)

checked :: B.Host a -> IO a
checked action = runExceptT action >>= either (fail . show) pure

reader :: String -> IO (IO (Maybe Char))
reader text = do
  ref <- newIORef text
  pure $ do
    xs <- readIORef ref
    case xs of
      [] -> pure Nothing
      c:cs -> writeIORef ref cs >> pure (Just c)

-- Reset between timed bursts. Keep the reset and all preparation
-- outside both the thread allocation counter and the CPU interval.
bench :: Int -> IO () -> IO () -> IO [String]
bench burst reset once = do
  let sample = do
        performGC
        let loop !n !elapsed !bytes
              | elapsed >= 12000000 = pure (elapsed `div` n,bytes `div` n)
              | otherwise = do
                  reset
                  a <- getAllocationCounter
                  start <- getCPUTime
                  replicateM_ burst once
                  end <- getCPUTime
                  b <- getAllocationCounter
                  loop (n+toInteger burst) (elapsed+(end-start) `div` 1000)
                    (bytes+toInteger (a-b))
        loop 0 0 0
  reset >> once
  samples <- replicateM 7 sample
  let (ns,bytes) = sort samples !! 3
  pure [show ns,show bytes]

{-# NOINLINE interpret #-}
interpret :: IORef Val -> (Val -> Val) -> IO ()
interpret ref run = readIORef ref >>= evaluate . run >> pure ()

sourceCase :: String -> FilePath -> Val -> Val -> IO ()
sourceCase name path state input = do
  term <- compileFile path >>= either fail (pure . cStep)
  study name term state input

study :: String -> Term -> Val -> Val -> IO ()
study name term state input = do
  let graph = G.lower G.Branch (compile True term)
      tape = M.flatten (M.prepare graph)
      cap = 65536
      limits = B.Limits cap 256 1048576 65536 1048576
      boundary = pairV (pairV (N (nodeCount state)) (N (nodeCount input))) (pairV state input)
      run = evalWith True term
      expected = run boundary
      estimate = P.predict graph boundary
      count = fromIntegral (P.instructions estimate)
      raw = filter (/=' ') (showVal input)
      seed = showVal state
  unless (expected == P.answer estimate && count <= 2000000) (fail name)
  let open = do
        src <- reader (showVal boundary)
        checked $ do
          heap <- B.vm (M.startBoundary M.OnFull cap 256 tape) >>= B.st . M.limitSweeps
          (v,_,_) <- B.parse heap limits src
          pure (heap,v)
  (shortHeap,shortInput) <- open
  short <- runExceptT (B.vm (M.dispatchWithin (Just (count-1)) tape shortHeap shortInput))
  unless (short == Left M.InstructionLimit) (fail (name ++ " instruction limit"))
  (heap,x) <- open
  let reset = stToIO $ M.reclaim heap [x] >> M.beginStep heap
      dispatch k = checked (B.vm (M.dispatchWithin (Just k) tape heap x))
  reset
  (result,stats,_) <- dispatch count
  output <- newIORef []
  _ <- checked (B.writeValue heap limits result (\c -> modifyIORef' output (c:)))
  actual <- reverse <$> readIORef output
  unless (actual == showVal expected && M.collections stats == 0) (fail (name ++ " dispatch"))
  let fresh = M.pairCells stats + M.limbCells stats
      burst = max 1 (min 2048 (8192 `div` max 1 fresh))
      once = void (dispatch 2000000)
  reset
  replicateM_ burst once
  totals <- stToIO (M.counters heap)
  unless (M.collections totals == 0 && M.pairCells totals + M.limbCells totals == burst*fresh)
    (fail (name ++ " unexpected collection"))
  ref <- newIORef boundary
  digits <- bench 128 (pure ()) (interpret ref run)
  flat <- bench burst reset once
  let session capacity = do
        source <- reader seed
        h <- S.initialize S.Deferred M.OnFull limits{B.cells=capacity} 2000000 tape (Just source)
               >>= either (fail . show) pure
        let advance sink = do
              src <- reader raw
              S.advance h src sink (pure ()) >>= either (fail . show) pure
        buf <- newIORef []
        step <- advance (\c -> modifyIORef' buf (c:))
        text <- reverse <$> readIORef buf
        unless (text == showVal (sndV expected)) (fail (name ++ " session"))
        times <- bench 64 (pure ()) (void (advance (const (pure ()))))
        let s = B.arenaStats (S.report step)
        putStrLn (intercalate "," ([name,show capacity,show count,show (M.pairCells stats),
          show (M.limbCells stats),show (M.collections s),show (M.swept s)] ++ digits ++ flat ++ times))
  session cap
  when (name == "fib7") (session 128)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  putStrLn "program,session_cells,instructions,dispatch_pairs,dispatch_limbs,session_collections,session_swept,digits_ns,digits_bytes,flat_ns,flat_bytes,session_ns,session_bytes"
  let rev = map N [1..64]
  sourceCase "reverse64" "test/cases/ok_local_rev.surface" (listV (reverse rev)) (listV rev)
  sourceCase "fib7" "test/cases/ok_fib.surface" zeroV (N 7)
  sourceCase "fib14" "test/cases/ok_fib.surface" zeroV (N 14)
  sourceCase "sum16" "examples/sumlist.surface" zeroV (listV (map N [1..16]))
  sourceCase "gcd" "examples/gcd.surface" zeroV (pairV (N 55) (N 34))
  sourceCase "counter" "examples/counter.surface" (N 1000) (N 1)
  sourceCase "gcdWide" "examples/gcd.surface" zeroV (pairV (N (2^(128::Int)-1)) (N (2^(64::Int)+1)))
  -- The initial one also supplies the continue flag. This leaves
  -- Back alone, or one Cons followed by Back, in the hot loop.
  forM_ [("back",Id),("compressed",Pair Zero Id),("pairs",Pair one Id)] $ \(name,update) ->
    study name (Pair (Snd >>> Snd) one >>> Repeat (go update) >>> Fst >>> Pair Zero Id)
      zeroV (N 2048)
