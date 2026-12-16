module ArenaReportStudy where

import ArenaReport
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Cost as C
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Control.Monad
import Core.Eval (evalWith)
import Core.Library
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.Either (isLeft)
import Data.List (intercalate,isPrefixOf,isSuffixOf,sort)
import qualified ManagementBound as MB
import Surface.Compile (compileFile,cStep)
import System.Directory (listDirectory)
import System.Environment (getArgs)
import System.IO

check :: Bool -> String -> IO ()
check ok why = unless ok (fail why)

run :: String -> Term -> [Val] -> IO ()
run label term inputs = do
  let graph = G.lower G.Branch (compile True term)
      (plan,scheduled) = either (error . show) id (M.prepareScheduled graph)
      flat = M.flatten plan
      saved schema = do
        predictor <- either fail pure (generate schema term)
        let text = save schema predictor
        (s,t) <- either fail pure (load text)
        check (s == schema) "schema mismatch"
        pure (text,t)
  (_,basic) <- saved Standard
  (text,full) <- saved Resources
  let prepare = M.flatten . M.prepare . G.lower G.Branch . compile True
      tape = prepare full
      basicTape = prepare basic
      execute t x = fst (fst (M.executeFlat M.OnFull 262144 512 (M.fuelSlots t) t x))
      standard = evalWith True basic
      report = evalWith True full
      trial old (j,input) = do
        let boundary = pairV (pairV (N (nodeCount old)) (N (nodeCount input))) (pairV old input)
            y = evalWith True term boundary
            f = C.forecast scheduled old input
            answer = report boundary
            actual = execute tape boundary
            standardAnswer = standard boundary
            tag = label ++ "-" ++ show j
        check (actual == Right answer) (tag ++ " arena mismatch " ++ show actual)
        row <- either fail pure (decode Resources answer)
        check (execute basicTape boundary == Right standardAnswer) (tag ++ " standard mismatch")
        base <- either fail pure (decode Standard standardAnswer)
        check (base == take 2 row) (tag ++ " schema disagreement")
        case map snd row of
          [time,space,steps,fresh,capacity,width,host] -> do
            let c = max 65536 capacity
                w = max 256 width
                limits = B.Limits (fromIntegral c) (fromIntegral w) 1048576 65536 1048576
                b = MB.budget (M.layout plan) flat limits c f old input y
                ((value,stats),_) = M.executeFlat M.OnFull (fromIntegral capacity)
                  (fromIntegral width) (M.fuelSlots flat) flat boundary
            check (value == Right y && M.collections stats == 0) (tag ++ " dispatch")
            check (time == C.dispatchWork f && steps == C.dispatchInstructions f
                && fresh == C.freshCells f && capacity >= C.capacityCells f
                && width >= C.scratchWords f && host >= MB.hostGC b
                && MB.dispatchPasses b == 0
                && space >= MB.reserved b + MB.sharedArrays b + MB.transientTotal b)
              (tag ++ " disagreement " ++ show (row,f,b))
            putStrLn $ intercalate "," (tag:show (length text):show (M.instructionCount tape):
              map show [time,space,steps,fresh,capacity,C.capacityCells f,width,C.scratchWords f,host])
          _ -> fail "bad resource layout"
        pure (fstV y)
  void (foldM trial zeroV (zip [1::Int ..] inputs))

main :: IO ()
main = do
  argv <- getArgs
  let (model,args) = case argv of
        "--requirements":rest -> (Requirements,rest)
        _ -> (Cumulative,argv)
  case args of
    [] | null argv -> study
    [file,name] | Just schema <- lookup name [("standard",Standard),("resources",Resources)] -> do
      step <- cStep <$> (compileFile file >>= either fail pure)
      predictor <- either fail pure (generateFor model schema step)
      putStr (saveFor model schema predictor)
    _ -> fail "usage: run-arena-report.sh [[--requirements] FILE standard|resources]"

study :: IO ()
study = do
  hSetBuffering stdout LineBuffering
  let invalid = ["",save Standard Id ++ save Resources Id,
                 "-- newlang-cost 1 reference standard\ncost = id",
                 "-- newlang-cost 1 arena-cumulative-draft1 unknown\ncost = id"]
  check (all (isLeft . load) invalid && isLeft (decode Standard zeroV)
      && isLeft (decode Standard (pairV (pairV (N 1) zeroV) zeroV))
      && decode Standard (N 1) == Right [("time",0),("space",0)]) "bad metadata or shape"
  putStrLn "case,savedBytes,tape,time,space,instructions,fresh,capacity,nativeCapacity,bankWords,nativeWords,hostGC"
  files <- sort . filter (\s -> take 1 s >= "a" && ".surface" `isSuffixOf` s) <$> listDirectory "test/cases"
  forM_ files $ \name -> do
    let file = "test/cases/" ++ name
    ls <- lines <$> readFile file
    unless (any ("-- expect-error: " `isPrefixOf`) ls) $ do
      let prefix = "-- input: "
      inputs <- mapM (either fail pure . parseVal . drop (length prefix)) (filter (isPrefixOf prefix) ls)
      check (not (null inputs)) name
      step <- cStep <$> (compileFile file >>= either fail pure)
      run name step inputs
  let input = Snd >>> Snd
      wide = [N (bit k+j-1) | k <- [63,64,127,128,256], j <- [0..2]]
      mixed = [listV [N 1,N 0,N 2],pairV (N 1) (N (bit 128)),zeroV]
  run "wide" (Pair input input) (wide ++ mixed)
  run "split" input wide
  run "carry" (Pair Zero input) wide
  run "share" (Pair (Pair input input) input) mixed
  run "nested" (Pair Zero (input >>> Repeat (go (Pair one Id >>> Repeat (go suc)))))
    [pairV (N k) (N 3) | k <- [0..5]]
  run "cells-floor" (Pair Zero (input >>> addT)) [pairV (pairV (N 1) zeroV) (N 65536)]
  run "bank-floor" (Pair Zero input) [N (bit 16384)]
  forM_ allPrims $ \p -> run (show p) (Pair Zero (input >>> primTerm p))
    [pairV a b | a <- mixed ++ [N (bit 127)], b <- [zeroV,N 3]]
