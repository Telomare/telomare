{-# LANGUAGE LambdaCase #-}
module ManagementStudy where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Cost as C
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import Control.Monad
import Control.Monad.ST
import Core.Eval (evalWith)
import Core.Library
import Core.Term
import Core.Value
import Data.IORef
import Data.List (intercalate,partition)
import Data.STRef
import ManagementBound
import Numeric.Natural

source :: Val -> IO (IO (Maybe Char))
source v = do
  ref <- newIORef (showVal v)
  pure $ atomicModifyIORef' ref $ \case
    [] -> ([],Nothing)
    x:xs -> (xs,Just x)

score :: M.Pause -> Natural
score p = 1+n (M.rootTests p)+n (M.mapBytes p)+3*n (M.liveCells p)+n (M.sweepSlots p)

n :: Int -> Natural
n = fromIntegral

study :: String -> Term -> Val -> Int -> [(Val,Maybe M.Failure)] -> IO ()
study label term seed cap rows = do
  Right (plan,graph) <- pure $ M.prepareScheduled (G.lower G.Branch (compile True term))
  let flat = M.flatten plan
      limits = B.Limits cap 8 65536 4096 65536
  seedSource <- source seed
  Right (S.Session policy lim steps tape a parser lock) <-
    S.initialize S.Deferred M.OnFull limits 100000 flat (Just seedSource)
  let heap = M.instrument (pure 0) (M.note a . M.GC) a
      session = S.Session policy lim steps tape heap parser lock
  void $ foldM (step session heap (M.layout plan) flat limits graph) seed (zip [1::Int ..] rows)
  where
    step session heap layout flat limits graph old (i,(input,expected)) = do
      let sizes = pairV (N (nodeCount old)) (N (nodeCount input))
          result = evalWith True term (pairV sizes (pairV old input))
          next = fstV result
          forecast = C.forecast graph old input
          bound h = budget layout flat limits h forecast old input result
          row = label ++ "-" ++ show i
          check ok = unless ok (fail (row ++ " accounting mismatch"))
      high <- stToIO (M.activeRange heap)
      start <- stToIO (M.occupancy heap)
      let b = bound (n high)
          static = bound (n cap)
      stToIO (writeSTRef (M.events heap) [])
      src <- source input
      dest <- newIORef []
      response <- S.advance session src (\c -> modifyIORef' dest (c:)) (pure ())
      output <- reverse <$> readIORef dest
      events <- stToIO (readSTRef (M.events heap))
      end <- stToIO (M.occupancy heap)
      let pauses = [p | M.GC p <- events]
          (hosts,dispatch) = partition M.boundaryGC pauses
          clears = [n k | M.Clear k <- events]
          memo = [n k | M.Memo k <- events]
          buffers = [n k | M.Buffer k <- events]
          -- Only output measurement can overlap the digit buffer.
          outputMemo = [n k | M.Memo k <- takeWhile beforeBuffer events, not (null buffers)]
          beforeBuffer M.Buffer{} = False
          beforeBuffer _ = True
          peak = max (8*maximum (0:memo)) (8*maximum (0:outputMemo)+sum buffers)
          total = 8*sum memo+sum buffers
          host = sum clears + sum (map score hosts)
          work = sum (map score dispatch)
          retained = maybe next (const old) expected
      -- Guard the intended paths against changes in scheduling or the probes.
      case row of
        "history-3" -> check (high == 3001 && start == 1 && length memo == 2 && length clears == 3)
        "wide-1" -> check (buffers == [60])
        "split-1" -> check (length hosts == 2 && null dispatch)
        "count-1" -> check (length hosts == 3 && length memo == 4)
        "full-1" -> check (not (null dispatch))
        "shared-1" -> check (end == 13)
        _ -> pure ()
      case (response,expected) of
        (Left err,Just wanted) | err == wanted -> pure ()
        (Right s,Nothing) -> do
          let stats = B.arenaStats (S.report s)
          check (output == showVal (sndV result) && S.retainedCells s == end
              && M.collections stats == length pauses
              && M.marked stats == sum (map M.liveCells pauses)
              && M.swept stats == sum (map M.sweepSlots pauses)
              && n (M.highWater stats) <= C.capacityCells forecast)
        _ -> fail (row ++ " unexpected outcome " ++ show response)
      check (n start <= pinned old && n end <= pinned retained
          && length clears >= length hosts
          && all (<= prefix b) (memo ++ clears ++ map (n . M.sweepSlots) pauses)
          && peak <= transientPeak b && total <= transientTotal b
          && n (length hosts) <= hostPasses b && host <= hostGC b
          && n (length dispatch) <= dispatchPasses b && work <= dispatchGC b
          && hostGC b <= hostGC static)
      putStrLn $ intercalate "," (row:maybe "ok" show expected:map show
        [n cap,C.capacityCells forecast,n start,n high,n end,reserved b,sharedArrays b,
         peak,transientPeak b,total,transientTotal b,n (length hosts),host,hostGC b,
         hostGC static,n (length dispatch),dispatchPasses b,work,dispatchGC b,C.dispatchWork forecast])
      pure retained

main :: IO ()
main = do
  putStrLn "case,outcome,cells,forecast,start,high,end,reserved,shared,tempPeak,tempBound,tempTotal,totalBound,hosts,hostWork,hostBound,staticHost,passes,passBound,gcWork,gcBound,dispatchWork"
  let input = Snd >>> Snd
      replace = Pair input Zero
      xs k = listV (replicate k (N 1))
      small = xs 1
      ok v = (v,Nothing)
      wide = N (2^(190::Int))
      pulse = Pair Zero (input >>> Repeat (go (Pair one Id >>> mulT)))
      tick = pairV (N 1000) zeroV
  study "fresh" replace small 4096 [ok small]
  study "history" replace zeroV 4096 (map ok [xs 3000,small,small,small])
  study "wide" (Pair input input) zeroV 128 (map ok [wide,pairV wide wide,small])
  study "shared" (Pair (Pair input input) input) zeroV 64 [ok (xs 12),ok small]
  study "split" input zeroV 13 [ok wide]
  study "count" (Pair input input) zeroV 16 [ok (pairV wide wide)]
  study "full" (Pair (Snd >>> Fst) (input >>> Repeat (go (Pair one Id)))) small 16
    [(tick,Just M.Exhausted),ok (pairV (N 2) zeroV)]
  study "exact" pulse zeroV 1003 [ok tick]
  study "rollback" replace small 16 [(xs 20,Just M.InputTooLarge),ok small]
  forM_ [8,16,64,256,1024] $ \c -> study ("pulse" ++ show c) pulse zeroV c [ok tick]
  forM_ [32,56,60] $ \k -> study ("pins" ++ show k) pulse (xs k) 64 [ok tick]
