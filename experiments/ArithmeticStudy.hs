{-# LANGUAGE LambdaCase #-}
module ArithmeticStudy where

import qualified Admission as A
import qualified ArithmeticChecks
import ArithmeticProfile (profile)
import System.Environment (getArgs)
import AdmissionStudy (check,source)
import qualified ArenaReport as Report
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Cost as C
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Control.Monad
import Control.Monad.ST
import Control.Monad.Trans.Except
import Core.Library
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.List (nub,intercalate)
import qualified DirectPrediction as D
import DirectStudy (portable)
import qualified OriginalCost as Old
import qualified OriginalReport as Before
import qualified OriginalWorkspace as Prev
import qualified Reservation as R
import qualified WorkspacePrediction as W

-- Keep ordinary addition finite in practice. A numeric left operand
-- supports arbitrarily large right lengths without constructing a list.
inputs :: Prim -> [Val]
inputs op = nub $ numbers ++ [pairV l r | l <- numbers ++ trees, r <- numbers ++ trees,
  op /= PAdd || numeric l || spineLen r <= 8]
  where
    numeric N{} = True
    numeric _ = False
    numbers = map N ([0,1,2,3,7] ++ [bit k+j-1 | k <- [63,64,128,192,256],j <- [0..2]])
    trees = [pairV (N 3) (N n) | n <- [0,1,bit 63-1,bit 64-1,bit 128]] ++
            [pairV zeroV (pairV (N (bit 128)) (N 2))]

study :: Prim -> IO ()
study op = do
  let term = Snd >>> Snd >>> primTerm op
      graph = G.lower G.Branch (compile True term)
      single = M.flatten (M.prepare (G.lower G.Branch (compile True (primTerm op))))
  Right (p,scheduled) <- pure (M.prepareScheduled graph)
  let flat = M.flatten p
      base = A.fixed p flat
      start = runExceptT (B.vm (M.startBoundary M.OnFull 512 16 flat) >>= B.st . M.limitSweeps)
  Right cost <- pure (Report.generateFor Report.Requirements Report.Resources term)
  Right oldCost <- pure (Before.generateFor Before.Requirements Before.Resources term)
  check (show op ++ " generated term") (cost == oldCost)
  let predictor = M.flatten (M.prepare (G.lower G.Branch (compile True cost)))
  Right scratch <- runExceptT (B.vm (M.startBoundary M.OnFull 4096 16 predictor) >>= B.st . M.limitSweeps)
  Right live <- start
  Right heap <- start
  prev <- stToIO (Prev.prepare heap flat scheduled base)
  ws <- stToIO (W.prepare heap flat scheduled base)
  forM_ (inputs op) $ \v -> do
    let state = pairV (N 1) (N 2)
        sizes = pairV (N (nodeCount state)) (N (nodeCount v))
        x = pairV sizes (pairV state v)
        key = show op ++ " " ++ showVal v
        y = primVal op v
        C.Charge a b c = C.primitive op v y
        Old.Charge u w z = Old.primitive op v y
        estimate = C.predict graph x
    check (key ++ " charge") ((a,b,c) == (u,w,z))
    -- Run the isolated operation with no extra space for the step boundary.
    let capacity = fromIntegral (C.storage v + a)
        ((actual,stats),_) = M.executeFlat M.OnFull capacity (fromIntegral b) 0 single v
    check (key ++ " arena " ++ show (a,b,c,actual,stats))
      (actual == Right y && M.collections stats == 0 && M.pairCells stats + M.limbCells stats <= capacity)
    check (key ++ " host") (C.answer estimate == y && show estimate == show (Old.predict graph x))
    stToIO (M.reclaim live [] >> M.beginStep live)
    src <- source (showVal x)
    Right (root,_,_) <- runExceptT (B.parse live (B.Limits 512 16 65536 256 65536) src)
    high <- stToIO (M.activeRange live)
    let reset = A.snapshot live heap root high
        run budget = reset >> stToIO (W.predict ws root budget)
    reset
    Right old <- stToIO (Prev.predict prev root 100000)
    Right now@(result,fuel,_) <- run 100000
    check (key ++ " prediction") (old == now)
    report <- portable predictor scratch live root
    check (key ++ " portable report") $ case result of
      D.Exact r -> r == report
      D.NeedCore r s -> r == report || s == report
    check (key ++ " host report") (R.instructions report == C.instructions estimate &&
      R.work report == C.work estimate && R.fresh report == C.fresh estimate)
    cutoff <- run (fuel-1)
    retry <- run fuel
    check (key ++ " retry") (cutoff == Left W.OutOfFuel && retry == Right now)
  putStrLn (intercalate "," [primName op,show (length (inputs op))])

main :: IO ()
main = getArgs >>= \case
  [] -> ArithmeticChecks.checks >> putStrLn "primitive,records" >> mapM_ study allPrims
  ["profile"] -> profile
  _ -> fail "expected no arguments or profile +RTS -T"
