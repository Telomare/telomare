-- Differential checks against the two independent instruction loops.
module SharedDispatchStudy where

import qualified Admission as A
import AdmissionStudy (check,source)
import ArenaReport (generateFor,Model(Requirements),Schema(Resources))
import DirectStudy (portable)
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Cost as C
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified BaselineMachine as Old
import qualified BaselineWorkspace as Prev
import Control.Monad
import Control.Monad.ST
import Control.Monad.Trans.Except
import Core.Eval (evalWith)
import Core.Library
import Core.Term
import Core.Value
import Data.Array (elems)
import DispatchFamilies (families)
import Data.List (intercalate,nub)
import qualified DirectPrediction as D
import qualified Reservation as R
import qualified WorkspacePrediction as W

aliases :: M.Jump -> Bool
aliases op = case op of
  M.GetLeft i j -> i == j
  M.GetRight _ i j _ -> i == j
  M.MakePair _ i j k _ -> i == j || i == k
  M.Compute _ i _ j _ -> i == j
  M.Move i j _ -> i == j
  M.Enter _ i j k l _ -> i == k || i == l || j == k || j == l
  M.Back _ i j k l _ _ -> i == k || i == l || j == k || j == l
  _ -> False

study :: String -> Term -> [Val] -> IO Int
study name body inputs = do
  let term = Snd >>> Snd >>> body
      graph = G.lower G.Branch (compile True term)
      original = Old.flatten (Old.prepare graph)
  Right (p,scheduled) <- pure (M.prepareScheduled graph)
  let flat@(M.Flat _ depth tape) = M.flatten p
      base = A.fixed p flat
      start = runExceptT (B.vm (M.startBoundary M.OnFull 512 16 flat) >>= B.st . M.limitSweeps)
  Right cost <- pure (generateFor Requirements Resources term)
  let predictor = M.flatten (M.prepare (G.lower G.Branch (compile True cost)))
  Right scratch <- runExceptT (B.vm (M.startBoundary M.OnFull 4096 16 predictor) >>= B.st . M.limitSweeps)
  Right live <- start
  Right heap <- start
  prev <- stToIO (Prev.prepare heap flat scheduled base)
  ws <- stToIO (W.prepare heap flat scheduled base)
  forM_ inputs $ \v -> do
    let state = pairV (N 1) (N 2)
        sizes = pairV (N (nodeCount state)) (N (nodeCount v))
        x = pairV sizes (pairV state v)
        expected = evalWith True term x
        estimate = C.predict graph x
        count = fromIntegral (C.instructions estimate)
        key = show (name,body,v)
    -- Equality includes failure reason, value, all counters and fuel depth.
    forM_ [(512,16,False),(512,16,True),(8,1,False),(16,0,True)] $ \(cap,w,force) -> do
      let ((y,stats),d) = M.executeFlat (if force then M.EveryAllocation else M.OnFull) cap w depth flat x
          ((z,old),h) = Old.executeFlat (if force then Old.EveryAllocation else Old.OnFull)
            cap w depth original x
      check (key ++ " execution") (y == z && show stats == show old && d == h)
      when (cap == 512) (check (key ++ " oracle") (y == Right expected))
    stToIO (M.reclaim live [] >> M.beginStep live)
    src <- source (showVal x)
    Right (root,_,_) <- runExceptT (B.parse live (B.Limits 512 16 65536 256 65536) src)
    high <- stToIO (M.activeRange live)
    let reset = A.snapshot live heap root high
        run budget = reset >> stToIO (W.predict ws root budget)
        execute budget = reset >> runExceptT (B.vm (M.dispatchWithin (Just budget) flat heap root))
    short <- execute (count-1)
    check (key ++ " instruction cutoff") (short == Left M.InstructionLimit)
    Right _ <- execute count
    reset
    Right old <- stToIO (Prev.predict prev root 100000)
    Right now@(result,fuel,_) <- run 100000
    check (key ++ " prediction") (old == now)
    Right (boxed,_) <- stToIO (D.predict base scheduled live root 100000)
    let d = case result of D.Exact a -> a; D.NeedCore a _ -> a
    check (key ++ " direct") (boxed == result && R.instructions d == C.instructions estimate
                              && R.work d == C.work estimate && R.fresh d == C.fresh estimate)
    report <- portable predictor scratch live root
    check (key ++ " portable report") $ case result of
      D.Exact a -> a == report
      D.NeedCore a b -> a == report || b == report
    cutoff <- run (fuel-1)
    retry <- run fuel
    check (key ++ " retry") (cutoff == Left W.OutOfFuel && retry == Right now)
  pure (length (filter aliases (elems tape)))

main :: IO ()
main = do
  putStrLn "family,terms,records,aliasedInstructions"
  forM_ families $ \(label,terms,inputs) -> do
    let unique = nub terms
    counts <- mapM (\t -> study label t inputs) unique
    putStrLn (intercalate "," [label,show (length unique),show (length unique*length inputs),show (sum counts)])
