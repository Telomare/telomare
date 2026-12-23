module Main (main) where

import Control.Exception (bracket)
import Control.Monad (forM_, replicateM, unless, when)
import Data.List (isInfixOf, isPrefixOf)
import System.Directory
import System.Exit
import System.FilePath ((</>))
import System.IO
import System.Info (arch, os)
import System.Process (CreateProcess(..), StdStream(CreatePipe), proc,
                       readProcess, readProcessWithExitCode, waitForProcess, withCreateProcess)
import System.Timeout (timeout)
import Typed (typedTests)

withScratch :: (FilePath -> IO a) -> IO a
withScratch = bracket make removeDirectoryRecursive
  where
    make = do
      tmp <- getTemporaryDirectory
      (path,h) <- openTempFile tmp "telomare-cli"
      hClose h
      removeFile path
      createDirectory path
      pure path

check :: [String] -> String -> ExitCode -> String -> [String] -> IO ()
check args input status output messages = do
  actual@(code,out,err) <- readProcessWithExitCode "telomare" args input
  let diagnostics = if null messages then null err else all (`isInfixOf` err) messages
  unless (code == status && out == output && diagnostics) $
    fail (show args ++ " expected " ++ show (status,output,messages) ++ " got " ++ show actual)

-- Keep stdin open until both replies arrive. A whole-input reader would
-- block here, as would a reader waiting for a full buffer on the pipe.
streaming :: [String] -> IO ()
streaming = exchangeLines "3"

exchangeLines :: String -> [String] -> IO ()
exchangeLines second args = do
  let command = (proc "telomare" args) {std_in=CreatePipe, std_out=CreatePipe}
  withCreateProcess command $ \input output _ child -> case (input,output) of
    (Just src,Just dst) -> do
      hSetNewlineMode src noNewlineTranslation
      let exchange raw expected = do
            hPutStr src raw
            hFlush src
            reply <- timeout 5000000 (hGetLine dst)
            unless (reply == Just expected) (fail ("streaming reply " ++ show reply))
      exchange "1\n" "1"
      exchange "2\r\n" second
      hClose src
      status <- waitForProcess child
      unless (status == ExitSuccess) (fail (show status))
    _ -> fail "missing CLI pipe"

-- A fatal record must cancel a reader blocked on the next line.
fatalOpenPipe :: [String] -> IO ()
fatalOpenPipe args = do
  let command = (proc "telomare" args) {std_in=CreatePipe, std_err=CreatePipe}
  withCreateProcess command $ \input _ errors child -> case (input,errors) of
    (Just src,Just err) -> do
      hPutStrLn src "["
      hFlush src
      status <- timeout 5000000 (waitForProcess child)
      unless (status == Just (ExitFailure 1)) (fail ("fatal pipe " ++ show status))
      msg <- hGetLine err
      unless ("line 1 (InvalidSyntax)" `isInfixOf` msg) (fail msg)
    _ -> fail "missing CLI pipe"


-- Compare a certificate hit, a miss that still fits, and a rejection.
-- Separate state and input sizes reduce the all-inputs limit for 256
-- from 168272 to 45254. The per-record predictor is tighter still.
timeAdmission :: FilePath -> IO ()
timeAdmission saved = do
  let run file = ["stream",file,"--backend","interpreter"]
      count = run saved ++ ["--model","digits"]
      cap n = ["--max-time",show (n :: Int)]
      fits = cap 45254
      hit = "certified time <= 45254, skipped prediction"
  check (count ++ fits) "256\n" ExitSuccess "256\n" [hit]
  check (count ++ cap 45253) "256\n" ExitSuccess "256\n" ["time 26934, space 545"]
  check (count ++ fits ++ ["--budget","26933"]) "256\n" ExitSuccess ""
    ["time 26934","exceeds the budget"]
  check (count ++ cap 26933 ++ ["--budget","45254"]) "256\n" ExitSuccess ""
    ["no checked plan meets all ceilings"]
  check (count ++ ["--budget","45254","--measure"]) "256\n" ExitSuccess "256\n"
    [hit,"measured: time 22165"]
  check (count ++ fits ++ ["--cost"]) "256\n" ExitSuccess "256\n"
    ["bound:    time 26934, space 545"]
  check (count ++ fits ++ ["--prediction-timeout-ms","0"]) "256\n" ExitSuccess ""
    ["prediction incomplete (timeout)"]
  check (count ++ fits ++ ["--prediction-timeout-ms","5000"]) "256\n" ExitSuccess "256\n" [hit]
  -- A lower bound must strictly exceed the cap. A one-element list
  -- with more nodes than 128 still has just one traversal step.
  let over = "certified time >= 10151, skipped prediction"
  check (count ++ cap 10150) "128\n[128]\n64\n" ExitSuccess "1\n64\n"
    [over,"no checked plan meets all ceilings","time 83, space","certified time <= 9898"]
  check (count ++ cap 10151) "128\n" ExitSuccess "" ["time 12468, space","no plan fits"]
  check (count ++ cap 10000 ++ ["--cost"]) "128\n" ExitSuccess "" ["time 12468, space","no plan fits"]
  check (count ++ ["--budget","10000","--measure"]) "128\n" ExitSuccess ""
    [over,"exceeds the budget"]
  check (count ++ cap 16000 ++ ["--budget","10000"]) "128\n" ExitSuccess ""
    ["time 12468, space","exceeds the budget"]
  check (count ++ cap 10000 ++ ["--budget","9000"]) "128\n" ExitSuccess ""
    [over,"no checked plan meets all ceilings"]
  check (count ++ cap 10000 ++ ["--prediction-timeout-ms","0"]) "128\n" ExitSuccess ""
    ["prediction incomplete (timeout)"]
  -- A lower proof can work even when the upper analysis is inconclusive.
  check (run saved ++ cap 5000) "128\n" ExitSuccess "" ["certified time >= 5282"]
  forM_ ["--max-space","--max-allocation"] $ \field ->
    check (count ++ fits ++ [field,"0"]) "0\n" ExitSuccess "" ["no checked plan meets all ceilings"]
  -- The reference model cannot certify this traversal. A different
  -- model's proof must never stand in for a missing certificate.
  check (run saved ++ fits) "1\n" ExitSuccess "1\n" ["time 89, space 14"]
  check (run "examples/surface/Window.tel" ++ cap 19 ++ ["--state","1"])
    "1\n2\n" ExitSuccess "(1, 1)\n(1, 2)\n" ["certified time <= 19","time 8, space"]
  -- Both rejection paths leave the previous record as state.
  let stream = run "examples/surface/DualCount.tel" ++
               ["--model","digits","--state","1","--max-time","2272"]
  forM_ [([], "certified time >= 4718"), (["--cost"], "time 5807")] $ \(flags,msg) ->
    check (stream ++ flags) "0\n1\n64\n2\n0\n0\n" ExitSuccess "(1, 0)\n2\n(1, 2)\n(2, 0)\n1\n"
      [msg,"no checked plan meets all ceilings"]

streamContracts :: FilePath -> IO ()
streamContracts dir = do
  let build file = ["build",file,"--model","digits","-o",dir]
      window = build "examples/surface/Window.tel"
      nodes s i = ["--max-state-nodes",s,"--max-input-nodes",i]
      limits = nodes "1024" "1024"
      reject args reason = check args "" (ExitFailure 1) "" [reason]
      accept args messages = do
        (status,_,trace) <- readProcessWithExitCode "telomare" args ""
        unless (status == ExitSuccess && all (\msg -> isInfixOf msg trace) messages) (fail (show (args,trace)))
  forM_ ["--max-state-nodes","--max-input-nodes"] $ \flag ->
    reject (window ++ [flag,"1"]) "requires both"
  forM_ [["--domain","missing"],["--all-inputs"]] $ \other ->
    reject (window ++ limits ++ other) "mutually exclusive"
  reject (window ++ nodes "-1" "3") "nonnegative"
  reject (window ++ nodes "1" "2") "successor bound 2 exceeds state limit 1"
  let history = dir </> "History.tel"
  writeFile history "step (_, (s,i)) = ((i,s),0)\n"
  reject (build history ++ limits) "successor bound 2049 exceeds state limit 1024"
  forM_ [("time","55"),("space","2124"),("allocation","51")] $ \(field,n) ->
    reject (window ++ limits ++ ["--max-" ++ field,n]) (field ++ " bound ")
  forM_ ["Window.core","Window.cost.core"] $ \file -> do
    exists <- doesFileExist (dir </> file)
    when exists (fail ("failed stream certification wrote " ++ file))
  accept (window ++ limits ++ ["--max-time","56","--max-space","2125","--max-allocation","52"])
    ["inductive stream (digits/allocation)","successor nodes <= 1024, time <= 56, space <= 2125, allocation <= 52"]
  let saved = dir </> "Window.core"
  check ["stream",saved,"--state","2"] "3\n4\n" ExitSuccess "(2, 3)\n(3, 4)\n" []
  check ["eval",dir </> "Window.cost.core","((2,3),(2,3))"] "" ExitSuccess "(8, 13, 2)\n" []
  accept (window ++ nodes "0" "0") ["successor nodes <= 0"]
  accept (build "examples/surface/Relay.tel" ++ limits ++ ["--proof-opt","--max-time","29"])
    ["plan 0: inconclusive","plan 1: successor nodes <= 1024, time <= 29","chose rewrite 1"]
  let invariant name = ["--state-invariant",name]
      counter = build "examples/surface/WrappingCounter.tel"
      wrap = counter ++ nodes "15" "5" ++ invariant "valid"
      fixture = dir </> "State.tel"
      putSource = writeFile fixture . unlines
      verify name = build fixture ++ invariant name
  reject (counter ++ invariant "valid") "requires both"
  reject (counter ++ nodes "15" "5") "successor bound 16"
  reject (counter ++ nodes "14" "5" ++ invariant "valid") "cannot prove successor nodes <= 14"
  reject (wrap ++ ["--max-time","188"]) "time bound 189"
  accept (wrap ++ ["--max-time","189","--max-space","170","--max-allocation","140"])
    ["proved state invariant valid","successor nodes <= 15, time <= 189, space <= 170, allocation <= 140"]
  check ["stream",dir </> "WrappingCounter.core","--state","14"] "1\n2\n3\n" ExitSuccess "15\n0\n1\n" []
  putSource ["bad s = isNumeral s && fewerChildren emptyTree s","valid s = isNumeral s && shorterThan (forest s) 16",
             "wrong :: Fix List -> Nat","wrong s = 1","partial s requires isNumeral s","partial s = True",
             "step (_, (s,_)) = (extendTree s (natTree 1), s)"]
  forM_ [("missing","unknown state invariant"),("bad","at state zero"),("valid","on every successor"),
         ("wrong","must have type Fix List -> Bool"),("partial","precondition")] $ \(name,msg) ->
    reject (verify name ++ nodes "16" "5") msg
  -- A short right spine does not bound the size of the left child.
  putSource ["short s = fewerChildren s (natTree 2)","step (_, (s,i)) = (treeCons i emptyTree, s)"]
  reject (verify "short" ++ nodes "1" "3") "cannot prove successor nodes <= 1"
  accept (verify "short" ++ nodes "4" "3") ["proved state invariant short"]
  putSource ["valid s = case s of","  PackFix [] -> True","  PackFix (a:bs) -> withNat False (\\x -> withNat False (\\y -> x + y < 16) (PackFix bs)) a",
             "step (_, (s,_)) = (treeCons (restTree s) (firstTree s), s)"]
  accept (verify "valid" ++ nodes "16" "32") ["proved state invariant valid"]
  let stored = verify "good" ++ nodes "16" "32" ++ ["--proof-opt","--store",dir </> "store"]
      relay = "step (_, (s,i)) = (s, fmap listOps id (forest i))"
  putSource ["good s = isNumeral s",relay]
  accept stored ["proved state invariant good","chose rewrite 1"]
  putSource ["good s = isNumeral s && fewerChildren emptyTree s",relay]
  reject stored "at state zero"

proofOptimization :: FilePath -> IO ()
proofOptimization dir = do
  let demo = "examples/surface/Fusion.tel"
      optimized file = ["stream",file,"--backend","interpreter","--proof-opt","--model","digits"]
      fixture name body = do
        let file = dir </> (name ++ ".tel")
        writeFile file (unlines body)
        pure file
      unchanged name body expected = do
        file <- fixture name body
        check (optimized file) "2\n" ExitSuccess expected ["no applicable law"]
  -- No predictor, one predictor, both predictors and a certified
  -- rejection, with the original candidate indices in the trace.
  let relayRun = optimized "examples/surface/Relay.tel" ++ ["--max-time","14"]
      pairRun = optimized "examples/surface/Projections.tel"
  check relayRun "8\n" ExitSuccess "8\n"
    ["certified time <= 13, skipped prediction, chose rewrite 1"]
  check (relayRun ++ ["--cost"]) "8\n" ExitSuccess "8\n"
    ["0 (time 532","1 (time 13","frontier [1], chose rewrite 1"]
  check (relayRun ++ ["--prediction-timeout-ms","0"]) "8\n" ExitSuccess ""
    ["prediction incomplete (timeout)"]
  check (pairRun ++ ["--max-time","150"]) "1\n2\n8\n" ExitSuccess "1\n2\n"
    ["evaluated predictors [1], chose rewrite 1",
     "certified time >= 394, skipped prediction","no checked plan meets all ceilings"]
  check (pairRun ++ ["--max-time","10000","--budget","150"]) "2\n8\n" ExitSuccess "2\n"
    ["evaluated predictors [1], chose rewrite 1","exceeds the budget"]
  check (pairRun ++ ["--max-time","10000","--max-space","1000"]) "8\n" ExitSuccess "8\n"
    ["evaluated predictors [1], chose rewrite 1"]
  check (pairRun ++ ["--max-time","10000","--max-space","1000","--cost"]) "8\n" ExitSuccess "8\n"
    ["0 (time 1047","1 (time 548","frontier [1], chose rewrite 1"]
  check (optimized "examples/surface/Relay.tel" ++ ["--max-space","100","--max-allocation","100"])
    "8\n" ExitSuccess "8\n" ["certified time <= 13, skipped prediction, chose rewrite 1"]
  check (pairRun ++ ["--max-space","12"]) "8\n" ExitSuccess ""
    ["certified exclusions 0 space >= 13, 1 space >= 13, skipped prediction"]
  check (pairRun ++ ["--max-allocation","124"]) "8\n" ExitSuccess ""
    ["certified exclusions 0 allocation >= 296, 1 allocation >= 165, skipped prediction"]
  check (optimized demo ++ ["--schema","allocation","--cost","--measure","--budget","1500"])
    "2\n" ExitSuccess "25\n" ["Fusion.fusion","chose rewrite",
    "bound:    time 1499, space 141, allocation 680","measured: time 1326, space 53"]
  check ["stream",demo,"--backend","interpreter","--model","digits","--budget","1500"]
    "2\n" ExitSuccess "" ["exceeds the budget"]
  (code,_,err) <- readProcessWithExitCode "telomare"
    ["build","--proof-opt",demo,"-o",dir,"--model","digits"] ""
  unless (code == ExitSuccess && "chose rewrite" `isInfixOf` err) (fail err)
  check ["stream",dir </> "Fusion.core"] "0\n2\n3\n" ExitSuccess "17\n25\n32\n" []
  check ["eval",dir </> "Fusion.cost.core","((0,2),(0,2))"] "" ExitSuccess "(1499, 141)\n" []
  check ["stream",dir </> "Fusion.core","--backend","interpreter","--proof-opt"] ""
    (ExitFailure 1) "" ["requires a .tel"]
  check ["stream",demo,"--proof-opt"] "" (ExitFailure 1) "" ["requires --backend interpreter"]

  -- The middle record has a faster alternative but its space bound rises.
  -- Switch in both directions, using the actual previous state each time.
  stream <- fixture "Stream"
    ["step (_, (s,i)) = (i, (s,fmap listOps succ (fmap listOps (readNat 0) (forest i))))"]
  check (optimized stream ++ ["--cost","--measure"]) "[]\n[1,2]\n[]\n"
    ExitSuccess "1\n[0, 2, 3]\n([1, 2], 0)\n"
    ["chose rewrite","kept original","bound:    time 508, space 36","measured: time 463, space 25"]
  check (optimized stream ++ ["--budget","400"]) "[]\n[1,2]\n[]\n"
    ExitSuccess "1\n1\n" ["exceeds the budget"]
  check (optimized stream ++ ["--max-time","400","--max-space","44","--cost"])
    "[]\n[1,2]\n[]\n" ExitSuccess "1\n[0, 2, 3]\n([1, 2], 0)\n"
    ["bound:    time 378, space 44"]
  check (optimized stream ++ ["--max-time","400","--max-space","36"])
    "[]\n[1,2]\n[]\n" ExitSuccess "1\n1\n" ["no checked plan meets all ceilings"]
  check (optimized stream ++ ["--prediction-timeout-ms","0","--measure"])
    "[]\n[1,2]\n" ExitSuccess "" ["prediction incomplete (timeout)","selection:"]
  check (optimized demo ++ ["--max-allocation","679"]) "2\n" ExitSuccess ""
    ["allocation 680","no checked plan meets all ceilings"]
  check (optimized demo ++ ["--max-allocation","680","--schema","standard"])
    "" (ExitFailure 1) "" ["requires --schema allocation"]
  check (optimized demo ++ ["--max-time","-1"]) "" (ExitFailure 1) "" ["nonnegative"]
  check (optimized demo ++ ["--rewrite-limit","0"]) "" (ExitFailure 1) "" ["--rewrite-limit"]
  check ["build",demo,"--max-time","100"] "" (ExitFailure 1) "" ["require --domain"]
  let trade = "examples/surface/Tradeoffs.tel"
      domain = "examples/surface/Tradeoffs.domain"
      constrained = ["build",trade,"--domain",domain,"--model","digits","--proof-opt","-o",dir]
      bounds time = ["--max-time",time,"--max-space","71"]
      artifact = dir </> "Tradeoffs.core"
  check (optimized trade ++ ["--max-time","800"]) "[]\n2\n8\n"
    ExitSuccess "[0, 1, 0, 1]\n[[1, 1], 1, 0, 1]\n"
    ["evaluated predictors [1,3], chose rewrite 1","evaluated predictors [1], chose rewrite 1",
     "certified time >= 1062, skipped prediction"]
  check (optimized trade ++ ["--measure","--max-space","71","--max-allocation","395"]) "[]\n[1,2]\n8\n"
    ExitSuccess "[0, 1, 0, 1]\n[[2, 3], 1, 0, 1]\n"
    ["frontier [1,2]","chose rewrite 1","chose rewrite 2","predictor setup:","ns elapsed, 4 plans",
     "1 allocation >= 420","skipped prediction"]
  check (optimized trade ++ ["--max-space","71","--max-allocation","394"]) "[1,2]\n"
    ExitSuccess "" ["time 874, space 71, allocation 395","no checked plan meets all ceilings"]
  -- Neither the original nor full fusion fits. One partial rewrite does.
  check (constrained ++ bounds "874" ++ ["--rewrite-limit","1"]) "" (ExitFailure 1) ""
    ["rewrite search limit reached","no single checked plan"]
  check (constrained ++ bounds "873") "" (ExitFailure 1) "" ["no single checked plan"]
  exists <- doesFileExist artifact
  unless (not exists) (fail "failed certification wrote a program")
  (built,_,message) <- readProcessWithExitCode "telomare" (constrained ++ bounds "874") ""
  unless (built == ExitSuccess && "chose rewrite 2" `isInfixOf` message &&
          "2 boundaries" `isInfixOf` message) (fail message)
  check ["stream",artifact] "[]\n[1,2]\n" ExitSuccess "[0, 1, 0, 1]\n[[2, 3], 1, 0, 1]\n" []
  check ["eval",dir </> "Tradeoffs.cost.core","((0,5),(0,[1,2]))"] "" ExitSuccess "(874, 71)\n" []
  check ["build",stream,"--domain",domain,"-o",dir] "" (ExitFailure 1) "" ["successor outside domain"]
  let relay = "examples/surface/Relay.tel"
      universal = ["build",relay,"--all-inputs","--model","digits","-o",dir]
      symbolic = "--proof-opt"
      refuse flags msg = check (universal ++ flags) "" (ExitFailure 1) "" [msg]
  refuse ["--max-time","4+2D"] "could not certify"
  refuse [symbolic,"--max-time","1000+D"] "could not certify"
  refuse [symbolic,"--max-allocation","2D"] "could not certify"
  refuse [symbolic,"--max-space","H0+2D"] "could not certify"
  refuse [symbolic,"--max-space","900"] "must include inherited storage"
  refuse ["--max-time","-1+D"] "nonnegative integers"
  forM_ ["L+D","3L+4L","1+","DL","2*LD","D++L"] $ \bad ->
    refuse ["--max-time",bad] "nonnegative integers"
  refuse ["--domain",domain] "mutually exclusive"
  check ["build",demo,"--all-inputs","--model","digits",symbolic,"-o",dir] ""
    (ExitFailure 1) "" ["plan 0: inconclusive","plan 1: inconclusive","could not certify"]
  (ok,_,details) <- readProcessWithExitCode "telomare"
    (universal ++ [symbolic,"--max-time","4+2D","--max-space","H0+1+2D","--max-allocation","1+2D"]) ""
  unless (ok == ExitSuccess && all (`isInfixOf` details)
          ["plan 0: time <=","time <= 4+2D","space <= H0+1+2D","chose rewrite 1"]) (fail details)
  check ["stream",dir </> "Relay.core","--state","[3,4]"] "0\n2\n[1,2]\n" ExitSuccess "0\n2\n[1, 2]\n" []
  check ["eval",dir </> "Relay.cost.core","((0,2),(0,2))"] "" ExitSuccess "(9, 9, 6)\n" []
  let project = ["build","examples/surface/Projections.tel","--model","digits","--all-inputs","-o",dir]
      limits = ["--max-time","120LD","--max-space","H0+100LD","--max-allocation","100LD"]
  check (project ++ limits) "" (ExitFailure 1) "" ["could not certify"]
  check (project ++ [symbolic,"--max-time","149+25D+121L+18LD"])
    "" (ExitFailure 1) "" ["could not certify"]
  check (project ++ [symbolic,"--max-time","1000000+1000000L"])
    "" (ExitFailure 1) "" ["could not certify"]
  (passed,_,trace) <- readProcessWithExitCode "telomare" (project ++ (symbolic:limits)) ""
  unless (passed == ExitSuccess && all (`isInfixOf` trace)
          ["Functor.composition","149+25D+121L+19LD","chose rewrite 1"]) (fail trace)
  check ["stream",dir </> "Projections.core","--state","[1,2]"]
    "[]\n3\n[(1,2,3),(4,5,6)]\n" ExitSuccess "0\n3\n[2, 5]\n" []
  check ["eval",dir </> "Projections.cost.core","((0,5),(0,[1,2]))"] "" ExitSuccess "(137, 17, 65)\n" []
  let count = ["build","examples/surface/Length.tel","--all-inputs","-o",dir] ++ limits
  check (count ++ ["--model","reference"]) "" (ExitFailure 1) "" ["inconclusive","could not certify"]
  (counted,_,info) <- readProcessWithExitCode "telomare" (count ++ ["--model","digits"]) ""
  unless (counted == ExitSuccess && "kept original" `isInfixOf` info) (fail info)
  check ["stream",dir </> "Length.core"] "[]\n3\n[(1,2),0,7]\n" ExitSuccess "0\n3\n3\n" []
  check ["eval",dir </> "Length.cost.core","((0,5),(0,[1,2]))"] "" ExitSuccess "(137, 18, 67)\n" []
  timeAdmission (dir </> "Length.core")
  let dual = ["build","examples/surface/DualCount.tel","--contracts","--model","digits","-o",dir]
      ceilings = ["--all-inputs","--max-time","230LD","--max-space","H0+200LD","--max-allocation","200LD"]
  check dual "" (ExitFailure 1) "" ["--contracts requires --all-inputs"]
  check (dual ++ ["--all-inputs","--max-time","120LD"]) "" (ExitFailure 1) ""
    ["applied @Counts.tally#1, @Counts.tally#1","could not certify"]
  (builtDual,_,logDual) <- readProcessWithExitCode "telomare" (dual ++ ceilings) ""
  unless (builtDual == ExitSuccess && all (`isInfixOf` logDual)
          ["contract @Counts.tally#1: time <= 111+18D+126L+20LD",
           "applied @Counts.tally#1, @Counts.tally#1","time <= 274+46D+252L+40LD"]) (fail logDual)
  check ["stream",dir </> "DualCount.core","--state","[7]"] "[1,2]\n4\n[(1,2),0,7]\n"
    ExitSuccess "(1, 2)\n(2, 4)\n(4, 3)\n" []
  check ["eval",dir </> "DualCount.cost.core","((0,5),(0,[1,2]))"] "" ExitSuccess "(174, 18, 85)\n" []
  (fused,_,fusedLog) <- readProcessWithExitCode "telomare" (project ++ [symbolic,"--contracts"] ++ limits) ""
  unless (fused == ExitSuccess && all (`isInfixOf` fusedLog)
          ["applied @Prelude.map#1, @Prelude.map#2","applied @Prelude.map#3","chose rewrite 1"]) (fail fusedLog)
  (backwards,_,stats) <- readProcessWithExitCode "telomare"
    ["build","examples/surface/ReverseProject.tel","--model","digits","--all-inputs","-o",dir,
     "--max-time","190LD","--max-space","H0+165LD","--max-allocation","165LD"] ""
  unless (backwards == ExitSuccess && "kept original" `isInfixOf` stats) (fail stats)
  check ["stream",dir </> "ReverseProject.core"] "[]\n4\n[(1,2),(3,4),(5,6)]\n"
    ExitSuccess "0\n4\n[5, 3, 1]\n" []
  check ["eval",dir </> "ReverseProject.cost.core","((0,5),(0,[1,2]))"] "" ExitSuccess "(224, 22, 105)\n" []
  chain <- fixture "Chain"
    ["step (_, (s,i)) = (s, catMaybes (mapNested listOps maybeOps id",
     "  (mapNested listOps maybeOps odd (mapNested listOps maybeOps succ [Just (readNat 0 i)]))))"]
  check (optimized chain) "2\n" ExitSuccess "(1, 0)\n"
    ["Prelude.nestedComposition","Prelude.nestedIdentity","chose rewrite"]
  custom <- fixture "Custom"
    ["interface Action f where","  act :: (a -> b) -> f a -> f b",
     "  law merge g h x = act (compose g h) x === act g (act h x)",
     "implementation via :: Action List where","  act = fmap listOps",
     "step (_, (s,i)) = (s, act via succ (act via (\\x -> x * x) [readNat 0 i]))"]
  check (optimized custom) "2\n" ExitSuccess "(5, 0)\n" ["Custom.Action.merge","chose rewrite"]

  unchanged "Weaker"
    ["interface Action f where","  act :: (a -> b) -> f a -> f b",
     "interface Good f extends Action f where","  law unit x = act id x === x",
     "implementation plain :: Action Maybe where","  act _ _ = Nothing",
     "liftIt d h x = act d h x","law stronger d x = liftIt (d :: Good f) id x === x",
     "step (_, (s,i)) = (s, fromMaybe 77 (liftIt plain id (act plain id (Just (readNat 0 i)))))"] "77\n"
  unchanged "Mixed"
    ["implementation lists :: Functor List where","  fmap = map",
     "step (_, (s,i)) = (s, fmap listOps succ (fmap lists (\\x -> x * x) [readNat 0 i]))"] "(5, 0)\n"
  unchanged "Shadow"
    ["step (_, (s,i)) =","  let compose q p a = p (q a)",
     "  in (s, fmap listOps succ (fmap listOps (\\x -> x * x) [readNat 0 i]))"] "(5, 0)\n"
  unchanged "Scoped"
    ["step (_, (s,i)) =","  let fmap _ _ _ = [19]",
     "  in (s,fmap listOps id [readNat 0 i])"] "(19, 0)\n"
  unchanged "NoProof"
    ["nested f g h = fmap f (fmap g h)",
     "step (_, (s,_)) = (s, catMaybes (nested listOps maybeOps id [Just 2]))"] "(2, 0)\n"
  partial <- fixture "Partial"
    ["bad x requires x > 0","bad x = 12 % x",
     "step (_, (s,_)) = (s, fmap listOps id (fmap listOps bad [0]))"]
  check (optimized partial) "" (ExitFailure 1) "" ["cannot prove: the precondition"]

contentStore :: FilePath -> IO ()
contentStore dir = do
  let root = dir </> "store"
      file = dir </> "Tests.tel"
      helper = dir </> "Counts.tel"
      flags = ["--store",root]
      runTests more status messages = do
        (code,out,err) <- readProcessWithExitCode "telomare" (["test",file] ++ flags ++ more) ""
        unless (code == status && null err && all (`isInfixOf` out) messages &&
                not ("proof @Counts.tally " `isInfixOf` out))
          (fail (show (code,out,err,messages)))
      failed = ExitFailure 1
      old = copyFile "examples/surface/Counts.tel" helper
      warm = runTests [] ExitSuccess ["prelude [cached]","infer Counts.tally [cached]",
                                      "specialize testSum [cached]","proof testSum [cached]",
                                      "0 ran, 3 cached, 0 failed"]
  old
  copyFile "examples/surface/CountTests.tel" file
  runTests ["--no-cache"] ExitSuccess ["3 ran, 0 cached, 0 failed"]
  exists <- doesDirectoryExist root
  when exists (fail "--no-cache populated the store")
  runTests [] ExitSuccess ["proof testThree [miss]","3 ran, 0 cached, 0 failed"]
  warm
  runTests ["--no-cache"] ExitSuccess ["3 ran, 0 cached, 0 failed"]
  writeFile helper "export (tally)\ntally [] = 0\ntally (_:xs) = 2 + tally xs\n"
  runTests [] failed ["PASS testEmpty [ran]","FAIL testThree [ran]","PASS testSum [cached]",
                      "infer Tests.testThree [cached]","specialize testThree [miss]","specialize testSum [cached]",
                      "proof testThree [miss]","proof testSum [cached]",
                      "2 ran, 1 cached, 1 failed"]
  runTests [] failed ["FAIL testThree [cached]","0 ran, 3 cached, 1 failed"]
  old
  warm
  writeFile file "export (testRenamed)\nimport Counts\ntestRenamed = tally [2,5,7] == 3\n"
  runTests [] ExitSuccess ["infer Tests.testRenamed [cached]","specialize testRenamed [cached]",
                           "proof testRenamed [cached]","PASS testRenamed [cached]"]
  appendFile file "test_bad = 1\n"
  check (["test",file] ++ flags) "" failed "" ["test_bad must have type Bool"]
  writeFile file "export (x)\nx = 1\ntest_private = True\n"
  runTests [] ExitSuccess ["PASS test_private [cached]"]
  -- Erasing this annotation would give exactly the same term as above.
  writeFile file "test_private = assert (\\_ -> False) True\n"
  check (["test",file] ++ flags) "" failed "" ["cannot prove"]
  writeFile file "x = True\n"
  check (["test",file] ++ flags) "" failed "" ["no tests found"]
  -- A checksum failure must cause evaluation, even on an otherwise warm run.
  copyFile "examples/surface/CountTests.tel" file
  let results = root </> "artifacts"
  shards <- listDirectory results
  forM_ shards $ \shard -> do
    files <- listDirectory (results </> shard)
    forM_ files $ \f -> writeFile (results </> shard </> f) "true"
  runTests [] ExitSuccess ["prelude [miss]","infer Counts.tally [miss]","specialize testSum [miss]",
                           "proof testSum [miss]","3 ran, 0 cached, 0 failed"]
  warm
  let src = dir </> "Canonical.core"
      address body = do
        writeFile src body
        (code,out,err) <- readProcessWithExitCode "telomare" (["hash",src] ++ flags) ""
        unless (code == ExitSuccess && length out == 65 && null err) (fail (show (out,err)))
        pure (take 64 out)
      lookupTerm key = readProcessWithExitCode "telomare" (["show",key] ++ flags) ""
  first <- address "root = <(fst ; id) ; snd, iter(zero)>\n"
  second <- address "-- renamed\npart = fst ; snd\nrenamed = <part, iter(zero)>\n"
  unless (first == second) (fail "names or identity affect term IDs")
  (code,printed,err) <- lookupTerm first
  again <- address printed
  unless (code == ExitSuccess && null err && first == again) (fail "Core store round trip")
  child <- address "child = iter(zero)\n"
  writeFile (root </> "objects" </> take 2 child </> drop 2 child) "corrupt"
  check (["show",first] ++ flags) "" failed "" ["missing or corrupt"]
  check (["show","../unsafe"] ++ flags) "" failed "" ["SHA-256 ID"]
  _ <- address printed
  check (["show",first] ++ flags) "" ExitSuccess printed []

proofStore :: FilePath -> IO ()
proofStore dir = do
  let file = dir </> "Incremental.tel"
      helper = dir </> "Counts.tel"
      store = ["--store",dir </> "proofs"]
      verify = ["check",file] ++ store
      run = ["stream",file,"--backend","interpreter"] ++ store
      names = ["@Incremental.nextIndex","@Incremental.double","step"]
      hits = ["proof " ++ name ++ " [cached]" | name <- names]
      misses = ["proof " ++ name ++ " [miss]" | name <- names]
      restore = copyFile "examples/surface/Counts.tel" helper
  original <- readFile' "examples/surface/Incremental.tel"
  writeFile file original
  restore
  check verify "" ExitSuccess "ok\n"
    (["prelude [miss]","infer Incremental.nextIndex [miss]","specialize step [miss]"] ++ misses)
  check verify "" ExitSuccess "ok\n"
    (["prelude [cached]","infer Incremental.nextIndex [cached]","specialize step [cached]"] ++ hits)
  let expressions = ["stream","examples/surface/Expressions.tel","--backend","interpreter"] ++ store
  forM_ ["[miss]","[cached]"] $ \status ->
    check expressions "[2,3,4]\n" ExitSuccess "9\n"
      [stage ++ " " ++ status | stage <- ["infer Recursion.project","infer Recursion.embed",
                                         "specialize @Expressions.total","proof step"]]
  let trees = dir </> "LayeredTree.tel"
      client = dir </> "TreeFolds.tel"
      runTrees = ["stream",client,"--backend","interpreter"] ++ store
  copyFile "examples/surface/LayeredTree.tel" trees
  copyFile "examples/surface/TreeFolds.tel" client
  forM_ ["[miss]","[cached]"] $ \status ->
    check runTrees "[1,2,3]\n" ExitSuccess "(6, 6)\n"
      [stage ++ " " ++ status | stage <- ["infer LayeredTree.Tree.project",
          "infer LayeredTree.@impl.Tree.Layer.functor.fmap","infer TreeFolds.total","proof step"]]
  appendFile trees "\nexport (Tree, Leaf, Node, Tree.Layer, Tree.Layer.Leaf, Tree.Layer.Node, Tree.Layer.functor)\n"
  check runTrees "0\n" (ExitFailure 1) "" ["private name Tree.recursive"]
  -- A helper can change the proof without changing the methods' types.
  let mirror = dir </> "Mirror.tel"
      checkMirror = ["check",mirror] ++ store
  pairSource <- readFile' "test/cases/ok_layer_iso.tel"
  writeFile mirror pairSource
  check checkMirror "" ExitSuccess "ok\n" ["infer Mirror.into [miss]"]
  check checkMirror "" ExitSuccess "ok\n" ["infer Mirror.into [cached]"]
  writeFile mirror (unlines [if line == "into (Tree.Layer.Node l r) = Node r l"
                             then "into (Tree.Layer.Node l r) = Node l r" else line
                            | line <- lines pairSource])
  check checkMirror "" (ExitFailure 1) "" ["cannot prove law mirror.treeRoundTrip"]
  -- Locations and spellings belong to the invocation, even across modules.
  writeFile file ("-- new positions\n" ++ original)
  check verify "" ExitSuccess "ok\n" (["infer Incremental.step [cached]","specialize step [cached]"] ++ hits)
  writeFile helper "export (countItems)\n\ncountItems [] = 0\ncountItems (_:rest) = 1 + countItems rest\n"
  writeFile file (unlines [if line == "nextIndex xs = tally xs + 1"
                           then "nextIndex items = countItems items + 1" else line
                          | line <- lines original])
  check verify "" ExitSuccess "ok\n"
    ["infer Counts.countItems [cached]","infer Incremental.nextIndex [cached]",
     "specialize @Incremental.nextIndex [cached]","specialize step [cached]"]
  let moved = dir </> "App.tel"
  copyFile file moved
  check (["check",moved] ++ store) "" ExitSuccess "ok\n"
    ["infer App.nextIndex [cached]","specialize @App.nextIndex [cached]","specialize step [cached]"]
  -- An unused function changes the fresh supply but has no runtime role.
  appendFile file "extra f x = f (f x)\n"
  check verify "" ExitSuccess "ok\n"
    ["infer Incremental.extra [miss]","infer Incremental.double [cached]",
     "infer Incremental.nextIndex [cached]","specialize step [cached]"]
  restore
  writeFile file original
  check run "3\n" ExitSuccess "(3, 6)\n" ("specialize step [cached]" : hits)
  writeFile helper "export (tally)\ntally [] = 0\ntally (_:xs) = 2 + tally xs\n"
  check verify "" ExitSuccess "ok\n"
    ["infer Counts.tally [miss]","infer Incremental.nextIndex [cached]",
     "infer Incremental.double [cached]","infer Incremental.step [cached]",
     "specialize @Incremental.nextIndex [miss]","specialize @Incremental.double [cached]",
     "specialize step [miss]","proof @Incremental.nextIndex [miss]",
     "proof @Incremental.double [cached]","proof step [miss]"]
  check run "3\n" ExitSuccess "(5, 6)\n" hits
  -- The client depends on the imported type even if its own source and
  -- the provider's allocation of inference variables stay the same.
  let constant x = writeFile helper ("export (tally)\ntally [] = " ++ x ++ "\ntally (_:xs) = tally xs\n")
  constant "0"
  check verify "" ExitSuccess "ok\n" ["specialize @Incremental.nextIndex [miss]"]
  constant "False"
  check verify "" (ExitFailure 1) "" ["in definition nextIndex","cannot unify Bool with Nat"]
  restore
  check verify "" ExitSuccess "ok\n" hits
  -- The emitted Core is unchanged by this annotation. A cached success
  -- must never mask a new obligation, even after a source position change.
  let invalid = unlines [if line == "double x = x + x"
                         then "double x = assert (\\_ -> False) (x + x)" else line
                        | line <- lines original]
  writeFile file invalid
  check verify "" (ExitFailure 1) "" ["checking @Incremental.double",":8:12: cannot prove"]
  writeFile file ("\n" ++ invalid)
  check verify "" (ExitFailure 1) "" [":9:12: cannot prove"]
  -- A specialization survives a failed proof. Rebind both the label
  -- inside its obligation and the site when checking it again.
  writeFile file "first n ensures \\r -> False\nfirst n = n\n"
  check verify "" (ExitFailure 1) "" [":2:1: cannot prove: the postcondition of @Incremental.first"]
  writeFile file "\nrenamed x ensures \\y -> False\nrenamed x = x\n"
  check verify "" (ExitFailure 1) "" [":3:1: cannot prove: the postcondition of @Incremental.renamed"]
  writeFile file original
  check verify "" ExitSuccess "ok\n" hits
  let scope = dir </> "Scope.tel"
      scoped = ["stream",scope,"--backend","interpreter"] ++ store
  writeFile scope "step (_, (s, i)) = (s, (\\x -> x) i)\n"
  check scoped "3\n" ExitSuccess "3\n" ["infer Scope.step [miss]"]
  writeFile scope "\nstep (_, (seed, raw)) = (seed, (\\seed -> seed) raw)\n"
  check scoped "3\n" ExitSuccess "3\n"
    ["infer Scope.step [cached]","specialize step [cached]",
     scope ++ ":2:34: warning: seed shadows an existing name"]
  writeFile scope "step (_, (seed, raw)) = (seed, (\\v -> seed) raw)\n"
  check scoped "3\n" ExitSuccess "0\n" ["infer Scope.step [miss]","specialize step [miss]"]
  writeFile scope "step (_, (seed, seed)) = (seed, (\\v -> v) seed)\n"
  check scoped "3\n" (ExitFailure 1) "" ["duplicate pattern binding"]
  -- Both the constructors and the patterns erase to pairs. Coverage
  -- evidence for a product must not leak into a tree specialization.
  let pairs pat make = "step (_,(_,i)) = (0,map (\\" ++ pat ++ " -> x) (map (\\y -> " ++ make ++ ") (forest i)))\n"
  writeFile scope (pairs "(x,_)" "(y,y)")
  forM_ ["[miss]","[cached]"] $ \status ->
    check scoped "[2,3]\n" ExitSuccess "[2, 3]\n" ["specialize step " ++ status]
  writeFile scope (pairs "(PackFix (x:_))" "treeCons y y")
  check scoped "[0]\n" (ExitFailure 1) "" ["the argument does not match the lambda's pattern"]
  -- Reuse the typed match and its specialization with a pending argument.
  copyFile "examples/surface/History.tel" scope
  forM_ ["[miss]","[cached]"] $ \status ->
    check scoped "[5]\n[3,1,4]\n" ExitSuccess "1\n(5, 1)\n"
      ["infer Scope.step " ++ status,"specialize step " ++ status]
  -- The TotalOrder argument needs a generated adapter for le. Give the
  -- adapter a different fresh ID and rename both type and term variables.
  let adapters = dir </> "Adapters.tel"
      adapt = ["stream",adapters,"--backend","interpreter"] ++ store
      program a parameter = unlines
        ["import OrderInstances","pick :: TotalOrder " ++ a ++ " -> " ++ a ++ " -> " ++ a ++ " -> " ++ a,
         "pick " ++ parameter ++ " x y = if le " ++ parameter ++ " x y then x else y",
         "step (_, (s,i)) = (s, pick ascending (readNat 0 i) 2)"]
  writeFile adapters (program "a" "order")
  check adapt "3\n" ExitSuccess "2\n" ["infer Adapters.pick [miss]"]
  writeFile adapters (program "item" "ordering" ++ "longer f x = f (f (f x))\n")
  check adapt "3\n" ExitSuccess "2\n"
    ["infer Adapters.longer [miss]","infer Adapters.pick [cached]",
     "specialize @Adapters.pick [cached]","specialize step [cached]"]
  -- A mutually recursive component must be checked and recovered as a unit.
  let mutual = dir </> "Mutual.tel"
      verifyMutual = ["check",mutual] ++ store
      group = "infer Mutual.even,odd "
  copyFile "test/cases/ok_mutual.tel" mutual
  check verifyMutual "" ExitSuccess "ok\n" [group ++ "[miss]"]
  check verifyMutual "" ExitSuccess "ok\n" [group ++ "[cached]","specialize step [cached]"]
  src <- readFile' mutual
  writeFile mutual (unlines [if line == "odd (PackFix []) = 0" then "odd (PackFix []) = 2" else line
                            | line <- lines src])
  check verifyMutual "" ExitSuccess "ok\n"
    [group ++ "[miss]","specialize step [miss]","proof step [miss]"]
  check (["stream",mutual,"--backend","interpreter"] ++ store) "1\n" ExitSuccess "2\n" [group ++ "[cached]"]
  let retry = dir </> "Retry.tel"
      runRetry = ["stream",retry,"--backend","interpreter"] ++ store
  copyFile "test/cases/ok_match_retry.tel" retry
  forM_ ["[miss]","[cached]"] $ \status ->
    check runRetry "(2, 1)\n" ExitSuccess "(2, 3)\n"
      ["specialize step " ++ status,"proof step " ++ status]
  copyFile "test/cases/bad_match_parent.tel" retry
  check runRetry "" (ExitFailure 1) "" ["no argument gets structurally smaller"]
  let optimized = ["build","examples/surface/Projections.tel","-o",dir,
                   "--proof-opt","--rewrite-limit","1"] ++ store
  forM_ ["[miss]","[cached]"] $ \status -> do
    (code,_,err) <- readProcessWithExitCode "telomare" optimized ""
    unless (code == ExitSuccess && all (`isInfixOf` err)
            ["specialize step " ++ status,"specialize proposal 1 " ++ status,
             "proof step " ++ status,"proof proposal 1 " ++ status,"chose rewrite 1"])
      (fail err)

analysisStore :: FilePath -> IO ()
analysisStore dir = do
  let root = dir </> "analysis"
      output = dir </> "programs"
      store = ["--store",root]
      dual = "examples/surface/DualCount.tel"
      len = "examples/surface/Length.tel"
      build file = ["build",file,"-o",output] ++ store
      contracts file = build file ++ ["--all-inputs","--contracts"]
      digits = ["--model","digits"]
      tally = contracts dual ++ digits
      cached = "store: contract @Counts.tally#1 digits [cached]"
      hit = "store: predictor digits/standard [cached]"
      miss = "store: predictor digits/standard [miss]"
      compiled args messages = do
        (code,_,err) <- readProcessWithExitCode "telomare" args ""
        unless (code == ExitSuccess && all (\msg -> isInfixOf msg err) messages)
          (fail (show (args,err,messages)))
      failed = ExitFailure 1
      cost = output </> "DualCount.cost.core"
  compiled tally ["store: contract @Counts.tally#1 digits [miss]",miss]
  cold <- readFile' cost
  compiled tally [cached,hit,"applied @Counts.tally#1, @Counts.tally#1","274+46D+252L+40LD"]
  warm <- readFile' cost
  unless (cold == warm) (fail "warm predictor changed the emitted program")
  -- Same traversal in another module, with a different caller and name.
  compiled (contracts len ++ digits)
    ["store: contract @Prelude.length#1 digits [cached]","applied @Prelude.length#1",miss]
  -- The cached proof does not certify new limits or another model.
  check (tally ++ ["--max-time","120LD"]) "" failed "" [cached,"could not certify"]
  check (contracts dual ++ ["--model","reference"]) "" failed ""
    ["store: contract @Counts.tally#1 reference [miss]","inconclusive","could not certify"]
  let domain = build len ++ digits ++ ["--domain","examples/surface/Tradeoffs.domain"]
  check (domain ++ ["--max-time","136"]) "" failed "" [hit,"no single checked plan"]
  compiled (domain ++ ["--max-time","137"]) [hit,"2 boundaries"]
  let run = ["stream",output </> "DualCount.core","--backend","interpreter","--cost"] ++ store
  check (run ++ digits) "[1,2]\n" ExitSuccess "3\n" [hit,"time 174, space 18"]
  check (run ++ digits ++ ["--budget","173"]) "[1,2]\n" ExitSuccess "" [hit,"exceeds the budget"]
  check (run ++ ["--model","reference"]) "[1,2]\n" ExitSuccess "3\n"
    ["store: predictor reference/standard [miss]","time 192, space 18"]
  compiled (tally ++ ["--schema","allocation"]) [cached,"store: predictor digits/allocation [miss]"]
  check (run ++ digits ++ ["--schema","allocation"]) "[1,2]\n" ExitSuccess "3\n"
    ["store: predictor digits/allocation [cached]","time 174, space 18, allocation 85"]
  check (["stream",dual] ++ store) "" failed "" ["requires --backend interpreter"]
  -- Damage the target of a valid predictor reference. Rebuild only that predictor.
  writeFile cost cold
  key <- take 64 <$> readProcess "telomare" (["hash",cost] ++ store) ""
  writeFile (root </> "objects" </> take 2 key </> drop 2 key) "damaged"
  compiled tally [cached,miss]
  compiled tally [cached,hit]

equivalenceGraph :: FilePath -> IO ()
equivalenceGraph dir = do
  let root = dir </> "graph"
      output = dir </> "graph-output"
      store = ["--store",root]
      common = store ++ ["--model","digits"]
      build file = ["build",file,"-o",output] ++ common
      optimized file = build file ++ ["--proof-opt"]
      successful args messages = do
        (code,_,err) <- readProcessWithExitCode "telomare" args ""
        unless (code == ExitSuccess && all (\msg -> isInfixOf msg err) messages)
          (fail (show (args,err,messages)))
        pure err
      failed = ExitFailure 1
      frontierHit = "frontier digits [cached]"
      frontierMiss = "frontier digits [miss]"
      stepKey name = take 64 <$> readProcess "telomare" (["hash",output </> name] ++ store) ""
      damageIncoming key = do
        let links = root </> "links"
        shards <- listDirectory links
        forM_ shards $ \shard -> do
          sources <- listDirectory (links </> shard)
          forM_ sources $ \source -> do
            let edge = links </> shard </> source </> key
            found <- doesFileExist edge
            if found then writeFile edge "damaged" else pure ()
      direct = dir </> "Direct.tel"
      same = "step (_, (s,i)) = (s, map id (forest i))\n"
      limits = ["--all-inputs","--contracts","--max-time","4+2D"]
      tight = optimized direct ++ limits
  writeFile direct same
  check tight "" failed "" ["no applicable law","could not certify"]
  -- Knowing that mapping id over a singleton is harmless doesn't
  -- establish a traversal equality on every argument.
  let singleton = dir </> "Singleton.tel"
  writeFile singleton "step (_, (s,i)) = (s, fmap listOps id [i])\n"
  _ <- successful (optimized singleton) ["stored 1 checked step equivalence"]
  check tight "" failed "" ["no applicable law","could not certify"]
  _ <- successful (optimized "examples/surface/Relay.tel" ++ limits)
    ["stored 1 checked step equivalence","Functor.identity"]
  check (build direct ++ limits) "" failed "" ["could not certify"]
  _ <- successful tight ["stored equivalence from plan 0 (forward)","Functor.identity",
                         "time <= 4+2D","chose rewrite 1"]
  -- The whole-step link no longer matches. Reuse the traversal only,
  -- recomputing the bound for the new state update.
  writeFile direct "step (_, (s,i)) = (i, map id (forest i))\n"
  check tight "" failed "" ["stored traversal","time <= 3+3D","could not certify"]
  _ <- successful (optimized direct ++ ["--all-inputs","--max-time","3+3D"])
    ["stored traversal","calls 1","chose rewrite 1"]
  writeFile direct "step (_, (s,i)) = (s, map firstTree (forest i))\n"
  check tight "" failed "" ["could not certify"]
  writeFile direct "step (_, (s,i)) = (s, assert (\\_ -> False) (map id (forest i)))\n"
  check tight "" failed "" ["cannot prove"]
  writeFile direct same
  _ <- successful tight ["stored equivalence from plan 0 (forward)"]

  let pair = "examples/surface/ProjectPair.tel"
      composed = optimized pair ++ ["--all-inputs","--contracts","--max-time","272+45D+242L+38LD"]
      rows = "[(1,2,3),(4,5,6)]\n[]\n"
      projected = "[0, 2, 5]\n([2, 5], 0)\n"
  check composed "" failed "" ["could not certify"]
  let both = "examples/surface/Combined.tel"
      combine = optimized both ++ ["--all-inputs","--contracts","--max-time","154+26D+121L+19LD"]
      combinedRows = "[0, 2, 5]\n([(1, 2, 3), (4, 5, 6)], 0)\n"
  check combine "" failed "" [frontierMiss,"Functor.identity","could not certify"]
  check combine "" failed "" [frontierHit,"could not certify"]
  -- Previously empty lookups must be invalidated by a new fusion proof.
  -- Keep the checked source rewrite as Projections.core so the damage
  -- test below targets the proof endpoint, not another extracted plan.
  _ <- successful (optimized "examples/surface/Projections.tel" ++
                   ["--all-inputs","--contracts","--rewrite-limit","1"])
    ["Functor.composition","stored 1 checked step equivalence","chose rewrite 1"]
  _ <- successful combine [frontierMiss,"e-graph used 2 traversal proofs","Functor.identity","Functor.composition",
                           "342+49D+273L+37LD","272+45D+236L+37LD","chose rewrite 1"]
  _ <- successful (combine ++ ["--rewrite-limit","1"]) ["chose rewrite 1","154+26D+121L+19LD"]
  check ["stream",output </> "Combined.core"] rows ExitSuccess combinedRows []
  check ["stream",both] rows ExitSuccess combinedRows []
  check (["stream",both,"--backend","interpreter","--cost","--proof-opt"] ++ common)
    rows ExitSuccess combinedRows ["time 309, space 39","time 139, space 34","time 40, space 33"]
  -- The identity separates the two calls in the source. A second round
  -- must find the fusion by matching through the merged argument class.
  let hidden = optimized "examples/surface/HiddenFusion.tel" ++
               ["--all-inputs","--contracts","--max-time","143+24D+121L+19LD"]
  check (hidden ++ ["--rewrite-limit","1"]) "" failed "" ["Functor.identity","could not certify"]
  hiddenLog <- successful (hidden ++ ["--rewrite-limit","2"])
    ["Functor.composition","time <= 143+24D+121L+19LD"]
  let chosen = [n | line <- lines hiddenLog, ["proof-opt:","chose","rewrite",n] <- [words line]]
  unless (any (\n -> isInfixOf ("plan " ++ n ++ " e-graph used 2 traversal proofs") hiddenLog) chosen)
    (fail hiddenLog)
  check ["stream",output </> "HiddenFusion.core"] rows ExitSuccess "[2, 5]\n0\n" []
  -- Equal arguments must make the two projections congruent. Sharing
  -- their result is required to meet the single-traversal ceiling.
  let congruent = "examples/surface/Congruent.tel"
      oneSlot = optimized congruent ++ ["--rewrite-limit","1"]
      priced = oneSlot ++ ["--all-inputs","--contracts"]
      cap = ["--max-time","151+25D+116L+18LD"]
      guided = "cost-directed extraction (digits)"
      congruentRows = "[[1, 4], 1, 4]\n1\n"
  -- Both implementations have 117 nodes. With a single slot the size
  -- heuristic misses the one that meets this universal ceiling.
  check (oneSlot ++ ["--all-inputs"] ++ cap) "" failed "" ["161+27D+116L+18LD","could not certify"]
  logOne <- successful (priced ++ cap) [guided,"Functor.identity","151+25D+116L+18LD","chose rewrite 1"]
  unless (not (isInfixOf "plan 2:" logOne)) (fail logOne)
  check (priced ++ ["--max-time","150+25D+116L+18LD"]) "" failed "" [guided,"could not certify"]
  check (priced ++ ["--max-space","H0+128+25D+95L+18LD"]) "" failed "" [guided,"could not certify"]
  _ <- successful (priced ++ ["--max-allocation","129+25D+95L+18LD"]) [guided,"chose rewrite 1"]
  -- Several edits yield the same best step after dead code elimination.
  -- The second slot must still reach a different implementation.
  logTwo <- successful (optimized congruent ++ ["--all-inputs","--contracts","--rewrite-limit","2"])
    ["plan 1: time <= 151+25D+116L+18LD","plan 2: time <="]
  unless (not (isInfixOf "plan 2: time <= 151+25D+116L+18LD" logTwo || isInfixOf "plan 3:" logTwo))
    (fail logTwo)
  check ["stream",output </> "Congruent.core"] rows ExitSuccess congruentRows []
  let finite = oneSlot ++ ["--domain","examples/surface/Tradeoffs.domain","--max-time"]
  check (finite ++ ["136"]) "" failed "" [guided,"no single checked plan"]
  _ <- successful (finite ++ ["137"]) [guided,"2 boundaries","time 137, space 17"]
  check (["stream",congruent,"--backend","interpreter","--cost","--proof-opt","--rewrite-limit","1"] ++ common)
    rows ExitSuccess congruentRows [guided,"time 139, space 34","time 43, space 8"]
  _ <- successful composed ["no applicable law","stored traversal","calls 2","applied stored-",
                            "272+45D+242L+38LD","chose rewrite 1"]
  check ["stream",output </> "ProjectPair.core"] rows ExitSuccess projected []
  check ["stream",pair] rows ExitSuccess projected []
  check (["stream",pair,"--backend","interpreter","--cost","--proof-opt"] ++ common)
    rows ExitSuccess projected ["time 347, space 39","time 171, space 34","chose rewrite 1"]
  -- A separate consumer still needs the inner traversal's result.
  let shared = dir </> "Shared.tel"
  writeFile shared "step (_, (s,i)) = let tails = map restTree (forest i) in (s,(tails, map firstTree tails))\n"
  _ <- successful (optimized shared ++ ["--contracts","--all-inputs","--max-time","281+47D+241L+38LD"])
    ["stored traversal","calls 1","chose rewrite 1"]
  check ["stream",output </> "Shared.core"] "[(1,2,3),(4,5,6)]\n" ExitSuccess "[[(2, 3), (5, 6)], 2, 5]\n" []

  -- Ordering partial combinations by time growth alone loses the fused
  -- plan. Keep both under the same limit, then price the actual record.
  let frontier = "examples/surface/Frontier.tel"
      comparePlans = ["stream",frontier,"--backend","interpreter","--proof-opt","--cost",
                      "--rewrite-limit","2"] ++ common
      record = "[1,2,3,4,5]\n"
      answer = "(1, [0, 1, 2, 3, 4], 5)\n"
      tightSpace = comparePlans ++ ["--max-space","69"]
  check comparePlans record ExitSuccess answer
    [frontierMiss,"Pareto frontier","frontier [1,2], chose rewrite 1","bound:    time 613, space 110"]
  check tightSpace record ExitSuccess answer
    [frontierHit,"frontier [1,2], chose rewrite 2","bound:    time 619, space 69"]
  check (tightSpace ++ ["--schema","allocation"]) record ExitSuccess answer
    [frontierHit,"predictor digits/allocation [miss]","bound:    time 619, space 69, allocation 320"]
  check (tightSpace ++ ["--max-time","613"]) record ExitSuccess ""
    [frontierHit,"frontier [1,2], no plan fits","no checked plan meets all ceilings"]
  -- Universal ceilings can reorder the two retained finalists. Earlier
  -- pruning decisions still have to match, even for the same caller.
  let universal n = optimized frontier ++ ["--all-inputs","--contracts","--rewrite-limit",n]
      fusedTime = "299+50D+241L+38LD"
      sharedTime = "358+51D+273L+37LD"
      changedPrefix = ["--max-time","417+69D+356L+56LD"]
  _ <- successful (universal "2" ++ ["--max-time",fusedTime])
    [frontierHit,"plan 1: time <= " ++ fusedTime,"plan 1 e-graph used 2 traversal proofs","chose rewrite 1"]
  -- A damaged finalist cannot be recovered from an intact frontier alone.
  fusedKey <- stepKey "Frontier.core"
  writeFile (root </> "objects" </> take 2 fusedKey </> drop 2 fusedKey) "damaged"
  check tightSpace record ExitSuccess answer [frontierMiss,"chose rewrite 2"]
  _ <- successful (universal "2") [frontierHit,"plan 1: time <= " ++ sharedTime]
  _ <- successful (universal "1") [frontierMiss,"plan 1: time <= " ++ sharedTime]
  _ <- successful (universal "1" ++ changedPrefix) [frontierMiss,"plan 1: time <= " ++ fusedTime]
  _ <- successful (universal "1" ++ changedPrefix) [frontierHit,"plan 1: time <= " ++ fusedTime]
  _ <- successful (["build",frontier,"-o",output,"--model","reference","--proof-opt",
                    "--all-inputs","--contracts","--rewrite-limit","2"] ++ store)
    ["frontier reference [miss]"]

  -- Fully fused -> original -> partially fused. Only the last fits.
  let fused = "examples/surface/Fused.tel"
      domain = ["--domain","examples/surface/Tradeoffs.domain","--max-space","71","--max-time","874"]
      certify = optimized fused ++ domain
      learn = optimized "examples/surface/Tradeoffs.tel"
  check certify "" failed "" ["no applicable law","no single checked plan"]
  _ <- successful learn ["stored 3 checked step equivalences","chose rewrite 1"]
  check (certify ++ ["--rewrite-limit","1"]) "" failed ""
    ["stored equivalence from plan 0 (backward)","no single checked plan"]
  trace <- successful certify ["stored equivalence from plan 0 (backward)",
                               "stored equivalence from plan 1 (forward)","time 874, space 71"]
  unless (length (filter (isInfixOf "stored equivalence from") (lines trace)) == 3)
    (fail "stored cycle duplicated an alternative")
  check ["eval",output </> "Fused.cost.core","((0,5),(0,[1,2]))"] "" ExitSuccess "(874, 71)\n" []
  check (["stream",fused,"--backend","interpreter","--cost","--max-space","71","--proof-opt"] ++ common)
    "[]\n[1,2]\n" ExitSuccess "[0, 1, 0, 1]\n[[2, 3], 1, 0, 1]\n"
    ["kept original","chose rewrite","time 383, space 62","time 874, space 71"]

  -- The selected term must remain reachable through a valid checked link.
  key <- stepKey "Fused.core"
  damageIncoming key
  check certify "" failed "" ["no single checked plan"]
  _ <- successful learn ["stored 3 checked step equivalences"]
  writeFile (root </> "objects" </> take 2 key </> drop 2 key) "damaged"
  check certify "" failed "" ["no single checked plan"]
  -- Unrelated proofs leave the frontier valid. Damage to a supporting
  -- checked link must revoke its derived traversal even on a warm run.
  check tightSpace record ExitSuccess answer [frontierHit,"chose rewrite 2"]
  stepKey "Projections.core" >>= damageIncoming
  check tightSpace record ExitSuccess "" [frontierMiss,"no checked plan meets all ceilings"]

terminalTests :: FilePath -> IO ()
terminalTests dir = do
  let hello = ["run","examples/hello.tel"]
      game = ["run","examples/tictactoe.tel"]
      failure = ExitFailure 1
      prompt = "Your name? "
      command = (proc "telomare" hello) {std_in=CreatePipe, std_out=CreatePipe}
  -- A prompt has no newline. It must arrive before the first line of input,
  -- and Exit must terminate even when the input pipe is still open.
  withCreateProcess command $ \input output _ child -> case (input,output) of
    (Just src,Just dst) -> do
      result <- timeout 10000000 $ do
        first <- replicateM (length prompt) (hGetChar dst)
        unless (first == prompt) (fail (show first))
        hPutStrLn src "Ada"
        hFlush src
        (,) <$> hGetLine dst <*> waitForProcess child
      unless (result == Just ("Hello, Ada!",ExitSuccess)) (fail (show result))
    _ -> fail "missing terminal pipes"
  check hello " Zoë 🌍 \r\n" ExitSuccess (prompt ++ "Hello,  Zoë 🌍 !\n") []
  check hello "\n" ExitSuccess (prompt ++ "Hello, !\n") []
  check hello "" ExitSuccess prompt []
  let board = "\n 1 | 2 | 3\n---+---+---\n 4 | 5 | 6\n---+---+---\n 7 | 8 | 9\n\n"
      turn p = "Player " ++ p ++ "'s turn (1-9, 0=new, q=quit): "
      center = "\n 1 | 2 | 3\n---+---+---\n 4 | X | 6\n---+---+---\n 7 | 8 | 9\n\n"
      initial = board ++ turn "X"
  check game "\n5\n5\n?\n0\nq\n1\n" ExitSuccess
    (initial ++ center ++ turn "O" ++ center ++ "Square taken! " ++ turn "O" ++
     center ++ "Enter 1-9 (0=new, q=quit). " ++ turn "O" ++ initial ++ "Goodbye!\n") []
  check game "" ExitSuccess (initial ++ "Goodbye!\n") []
  let app = dir </> "Conversation.tel"
  writeFile app (unlines ["import Terminal","wire Output = List Action",
    "respond s Start = (s, [])", "respond s (Line t) = (s, [Print t])",
    "respond s Quit = (s, [Print \"!\", Exit 7, Print \"ignored\"])", "step = terminal respond"])
  check ["run",app] "q\nlast" (ExitFailure 7) "qlast!" []
  writeFile app (unlines ["import Terminal","wire Output = List Action",
    "step (_, (s, _)) = (s, [natTree 0])"])
  check ["run",app] "" failure "" ["invalid action"]
  check ["run","examples/counter.tel"] "1\n" failure "" ["terminal interface","telomare stream"]
  check ["run","example.core"] "" failure "" ["telomare run FILE.tel","telomare stream"]
  check (hello ++ ["--backend","arena"]) "" failure "" ["telomare stream"]

-- Tiny Core compilers exercise the explicit compiler protocol.
-- The source is deliberately invalid so a seed fallback cannot pass.
compilerTests :: FilePath -> IO ()
compilerTests dir = do
  let source = dir </> "Client.tel"
      saved = dir </> "Compiler.core"
      flag = ["--compiler",saved]
      exe = dir </> "native compiler"
      native = ["--compiler",exe]
      bad args message = check args "" (ExitFailure 1) "" [message]
      pair a b = "<" ++ a ++ "," ++ b ++ ">"
      zero = "zero"
      list = foldr pair zero
      nat n = list (replicate n zero)
      -- The input is (sizes,(state,(version,bundle))).
      version = "snd ; snd ; fst"
      writeStep reply = writeFile saved ("step = " ++ pair zero reply ++ "\n")
      success args = do
        result@(status,_,err) <- readProcessWithExitCode "telomare" args ""
        unless (status == ExitSuccess && null err) (fail (show (args,result)))
      withNative test = when (arch == "x86_64" && os == "linux") $ do
        success ["compile",saved,"-o",exe]
        test
  writeFile source "law broken = False\n"
  -- Check version 3 leaves a singleton success reply after two tails.
  writeStep (version ++ " ; snd ; snd")
  check (["check",source] ++ flag) "" ExitSuccess "ok\n" []
  bad ["check",source,"--compiler",dir </> "missing"] "cannot access compiler"
  bad ["check",source,"--compiler-cells","10"] "requires --compiler"
  bad (["check",source] ++ flag ++ ["--compiler-cells","10"]) "requires an executable"
  bad (["check",source] ++ native ++ ["--compiler-cells","268435456"]) "requires an integer"
  withNative $ do
    withCurrentDirectory dir $
      check ["check","Client.tel","--compiler","native compiler"] "" ExitSuccess "ok\n" []
    bad (["check",source] ++ native ++ ["--compiler-cells","1"]) "arena refused"
    -- An executable .core is still read as Core.
    perms <- getPermissions saved
    setPermissions saved (perms {executable = True})
    check (["check",source] ++ flag) "" ExitSuccess "ok\n" []
  bad (["check",source] ++ flag ++ flag) "duplicate option"
  bad ["build",source,"--compiler"] "missing value"
  bad (["stream",saved] ++ flag) "requires a .tel input"
  bad (["check",source,"--store",dir] ++ flag) "requires the seed compiler"
  bad (["stream",source,"--backend","interpreter","--proof-opt"] ++ flag) "requires the seed compiler"
  bad (["build",source,"--all-inputs","--contracts"] ++ flag) "requires the seed compiler"
  bad (["build",source] ++ flag) "missing bundle header"
  writeStep (pair (nat 4) zero)
  bad (["check",source] ++ flag) "work limit"
  withNative $ bad (["check",source] ++ native) "work limit"
  -- Build version 2 selects root 1 for the clock. The step at root 0
  -- is snd, which returns the state and input unchanged.
  let header = list [nat 1,nat 1,nat 9,zero,version ++ " ; snd"]
      row tag = list [zero,zero,nat tag]
  writeStep (list [zero,header,row 3,row 1])
  check (["compile",source,"--emit","core"] ++ flag) "" ExitSuccess "step = snd\n" []
  withNative $ do
    check (["compile",source,"--emit","core"] ++ native) "" ExitSuccess "step = snd\n" []
    exchangeLines "2" (["stream",source,"--cells","100","--state","4"] ++ native)
    success (["build",source,"--model","digits","-o",dir </> "native"] ++ native)
    check ["stream",dir </> "native" </> "Client.core"] "7\n" ExitSuccess "7\n" []
  bad ["compile",source,"--emit","core","--name","named"] "--name is only supported"
  let seed = dir </> "Seed.tel"
      savedStep = dir </> "steps" </> "Seed.core"
  writeFile seed "step = snd\n"
  check ["compile",seed,"--emit","core","-o",savedStep] "" ExitSuccess (savedStep ++ "\n") []
  check ["stream",savedStep] "9\n" ExitSuccess "9\n" []
  forM_ [[],["--backend","interpreter"]] $ \backend ->
    check (["stream"] ++ flag ++ [source,"--state","4"] ++ backend)
      "2\n3\n" ExitSuccess "2\n3\n" []
  success (["compile",source,"--emit","asm","-o",dir </> "client.s"] ++ flag)
  let obj = ["compile",source,"--emit","obj","-o",dir </> "client.o"] ++ flag
  bad obj "expected a native x86-64 reply"
  success (["build",source,"--model","digits"] ++ flag)
  check ["stream",dir </> "Client.core"] "7\n" ExitSuccess "7\n" []
  let cost = dir </> "Client.cost.core"
  report <- readFile cost
  unless (report == "-- newlang-cost 1 digits standard\ncost = zero\n") (fail report)
  success (["build",source] ++ flag)
  reference <- readFile cost
  unless (isPrefixOf "-- newlang-cost 1 reference standard\n" reference) (fail reference)
  -- Certification must price the step independently of the supplied
  -- zero clock. No step on this domain meets a zero time ceiling.
  let domain = dir </> "client.domain"
  writeFile domain "state 0\ninput 1\n"
  bad (["build",source,"--model","digits","--domain",domain,"--max-time","0"] ++ flag)
    "no single checked plan meets all ceilings"
  writeStep (pair (nat 1) zero)
  bad obj "Rebuild BuildMain.core"
  let forecast = ["compile",source,"--emit","native-cost","-o",dir </> "forecast"]
  bad (forecast ++ ["--seed"]) "requires the self-hosted backend"
  bad ["compile",saved,"--emit","native-cost"] "requires a .tel input"
  bad (["compile",source,"--seed"] ++ flag) "cannot be combined"
  bad ["compile",source,"--seed","--seed"] "duplicate option"
  bad ["compile",source,"--compiler-cells","1"] "requires --compiler"
  bad (forecast ++ flag) "native forecast request 5"
  let profile = ["compile",source,"--emit","native-span"]
  bad (profile ++ ["--seed"]) "requires the self-hosted backend"
  bad ["compile",saved,"--emit","native-span"] "requires a .tel input"
  bad (profile ++ flag) "native span request 6"
  let ticks = ["compile",source,"--emit","native-time"]
  bad (ticks ++ ["--seed"]) "requires the self-hosted backend"
  bad ["compile",saved,"--emit","native-time"] "requires a .tel input"
  bad (ticks ++ flag) "native time request 7"
  -- The default compiler is part of the CLI, independent of the
  -- checkout and of executables or saved compilers in a project.
  let project = dir </> "isolated"
  createDirectory project
  withCurrentDirectory project $ do
    writeFile "BuildMain.core" "step = zero\n"
    writeFile "BuildMain" "#!/bin/sh\nexit 77\n"
    perms <- getPermissions "BuildMain"
    setPermissions "BuildMain" (perms {executable = True})
    writeFile "Invalid.tel" "law broken = False\n"
    bad ["compile","Invalid.tel","--emit","obj"] "Invalid:1:5 (99) unproved law"
    writeFile "Identity.tel" "step (_, (s,i)) = (s,i)\n"
    when (arch == "x86_64" && os == "linux") $ do
      success ["compile","Identity.tel","--emit","native-cost"]
      result <- readProcessWithExitCode "./Identity.native-cost" [] "0\n3\n"
      unless (result == (ExitSuccess,"[1, 1]\n[1, 1]\n","")) (fail (show result))
      success ["compile","Identity.tel","--emit","native-span"]
      spanResult <- readProcessWithExitCode "./Identity.native-span" ["--jobs","2"] "0\n3\n"
      unless (spanResult == (ExitSuccess,"[1, 1, 0, 0, 0, 1]\n[1, 1, 0, 0, 0, 1]\n",""))
        (fail (show spanResult))
      nativeTimeTests success
  -- The function count is one only for request 4.
  let nativeHeader = list [zero,zero,nat 10,nat 1,version ++ " ; snd ; snd ; snd"]
  writeStep (list [zero,nativeHeader,list [zero,zero,nat 11,nat 1,nat (256+195)],row 12])
  success obj
  withNative $ do
    success (["compile",source,"--emit","obj","-o",dir </> "native.o"] ++ native)
    -- The child can fail independently of the request protocol. Even
    -- plausible stdout must not hide an exit failure or a second reply.
    let script commands = writeFile exe ("#!/bin/sh\nread -r request\n" ++ commands ++ "\n")
    script "echo 1; echo 1"
    bad (["check",source] ++ native) "expected one compiler reply"
    script "echo 0"
    bad (["check",source] ++ native) "invalid check reply"
    script "echo invalid"
    bad (["check",source] ++ native) "invalid compiler reply"
    script "echo 1; echo failed >&2; exit 7"
    check (["check",source] ++ native) "" (ExitFailure 1) "" ["status 7","failed"]
  writeFile saved "step = <id,zero>\n"
  bad (["stream",source] ++ flag) "invalid compiler state"

-- Compare with the executable's meter, independently of native-cost.
-- Tight limits on the predictor also catch accidental use of the fallback.
nativeTimeTests :: ([String] -> IO ()) -> IO ()
nativeTimeTests compile = do
  let sample = unlines (map show [0..15 :: Int] ++ ["[7]","[1,2,2]","[3,4]","[[1,2],3]","20"])
      compareTime name source limit = do
        let file = name ++ ".tel"
            predict = "./" ++ name ++ ".native-time"
            state = ["--state","2"]
        writeFile file (unlines source)
        compile ["compile",file]
        compile ["compile",file,"--emit","native-time"]
        (status,_,stats) <- readProcessWithExitCode ("./" ++ name)
          (state ++ ["--parallel-stats","--jobs","4"]) sample
        let measured = [drop 7 x | x <- words stats, "debits=" `isPrefixOf` x]
        unless (status == ExitSuccess && length measured == length (lines sample)) (fail stats)
        result <- readProcessWithExitCode predict (state ++ ["--instructions",limit]) sample
        unless (result == (ExitSuccess,unlines measured,"")) (fail (show (name,result,measured)))
      cheap name limit input expected = do
        result <- readProcessWithExitCode ("./" ++ name ++ ".native-time")
          ["--instructions",limit] (input ++ "\n")
        unless (result == (ExitSuccess,expected ++ "\n","")) (fail (show (name,result)))
      fib = ["f n decreasing n", "f n = if n < 2 then n else f (n-1) + f (n-2)"]
      spinLoop = ["spin 0 x = x", "spin k x = spin (k-1) (x+1)"]
      fibStep name body = compareTime name
        (fib ++ ["step (_, (s,i)) = let n = readNat 0 i in " ++ body])
  compareTime "Count"
    [ "burn x 0 = x"
    , "burn x n = burn ((x * 48271 + n) % 2147483647) (n-1)"
    , "step (_, (s,i)) = (s,burn (readNat 0 s) (readNat 0 i))" ] "1"
  cheap "Count" "1" "1000000000000" "1000000000003"
  -- The three inputs have eight nodes but different spine lengths.
  -- The tail fold pays one visit per link, length pays two.
  compareTime "Spines"
    [ "total a [] = a", "total a (x:xs) = total (extendTree a x) xs"
    , "step (_, (s,i)) = let xs = forest i in (s,(length xs,total emptyTree xs))" ] "1"
  cheap "Spines" "1" "8" "29"
  cheap "Spines" "1" "[7]" "8"
  cheap "Spines" "1" "[1,2,2]" "14"
  -- Opposite child orders. One call in walk is a tail transfer.
  -- Read both size fields after the previous input becomes state.
  compareTime "Folds"
    [ "count (PackFix []) = 0"
    , "count (PackFix (x:xs)) = 1 + count x + count (PackFix xs)"
    , "walk (PackFix []) a = a"
    , "walk (PackFix (x:xs)) a = walk x (walk (PackFix xs) (a+1))"
    , "step (_, (s,i)) = (i,count s + walk i 0)" ] "1"
  cheap "Folds" "1" "1000000000000" "3000000000005"
  -- Same node count, different height. A numeral anywhere in a
  -- tree must be measured without expanding its chain of pairs.
  writeFile "Tree.tel" (unlines
    [ "count (PackFix []) = 0", "count (PackFix (x:xs)) = 1 + count x + count (PackFix xs)"
    , "step (_, (s,i)) = (s,count i)" ])
  compile ["compile","Tree.tel","--emit","native-span"]
  let balanced = iterate (\x -> "(" ++ x ++ "," ++ x ++ ")") "0" !! 10
      checkSpan name limit inputs expected = do
        result <- readProcessWithExitCode ("./" ++ name ++ ".native-span")
          ["--state","42","--jobs","4","--instructions",limit] (unlines inputs)
        unless (result == (ExitSuccess,unlines expected,"")) (fail (show (name,result)))
  checkSpan "Tree" "3000" [balanced,"1023"]
    ["(4095, 23, 1023, 10, 4602, 4608, 4094)","(4095, 2049, 1023, 1023, 2555, 2050, 2047)"]
  checkSpan "Tree" "500" ["1000000000000","(1,1000000000000)"]
    [ "(4000000000003, 2000000000003, 1000000000000, 1000000000000, 2000000000509, 2000000000004, 2000000000001)"
    , "(4000000000011, 2000000000005, 1000000000002, 1000000000001, 4000000000518, 4000000000014, 4000000000010)" ]
  -- Both calls descend, but neither visits the right child.
  compareTime "Overlap"
    [ "f (PackFix []) = 0", "f (PackFix (x:_)) = 1 + f x + f x"
    , "step (_, (s,i)) = (s,f i)" ] "50000"
  -- A non-tail call needs a resume. The cutoff differs from the stride.
  compareTime "Stride"
    [ "f n decreasing n", "f n = if n < 5 then n else 1 + f (n-3)"
    , "step (_, (s,i)) = (s,f (readNat 0 i))" ] "1"
  fibStep "Two" "(s,f n)" "22"
  cheap "Two" "26" "24" "300099"
  cheap "Two" "102" "100" "2292591376055268336403"
  -- The serial reserve follows the deepest chain of suspended calls.
  -- The predictor must finish even when the step would take 10^21 debits.
  compile ["compile","Two.tel","--emit","native-cost"]
  let forecast name limit state jobs inputs expected = do
        result <- readProcessWithExitCode ("./" ++ name ++ ".native-cost")
          ["--state",state,"--jobs",jobs,"--instructions",limit] (unlines inputs)
        unless (result == (ExitSuccess,unlines expected,"")) (fail (show (name,result)))
      checkCost = forecast "Two" "128"
  -- The same spine contributes one transfer per link, plus a resume
  -- only for the unary fold. Ordinary heads affect inherited storage.
  let compileSpine name source = do
        writeFile (name ++ ".tel") (unlines source)
        forM_ ["native-cost","native-span"] $ \mode ->
          compile ["compile",name ++ ".tel","--emit",mode]
      lengths name source ticks = do
        compileSpine name source
        let inputs = ["0","8","[7]","[1,2,2]","1000000000000","(1,1000000000000)"]
            rows = zip3 ticks ["4","5","6","8","5","6"] ["1","2","2","2","2","2"]
        forecast name "300" "42" "1" inputs
          ["(" ++ t ++ ", " ++ r ++ ", " ++ f ++ ")" | (t,r,f) <- rows]
        checkSpan name "300" inputs
          ["(" ++ t ++ ", " ++ t ++ ", 0, 0, " ++ f ++ ", " ++ r ++ ", " ++ f ++ ")" | (t,r,f) <- rows]
  lengths "Length" ["step (_, (s,i)) = (s,length (forest i))"]
    ["3","19","5","9","2000000000003","2000000000005"]
  lengths "TailLength" ["go [] n = n","go (_:xs) n = go xs (n+1)",
                        "step (_, (s,i)) = (s,go (forest i) 0)"]
    ["3","11","4","6","1000000000003","1000000000004"]
  -- An ordinary prefix adds a sum, a push and a pop. The tail
  -- projection shares the wide suffix, so it adds no decrement charge.
  let wideLists = ["9223372036854775811","(1,9223372036854775811)"]
  forecast "Length" "40" "42" "1" wideLists
    ["(18446744073709551625, 13, 16)","(18446744073709551627, 14, 19)"]
  checkSpan "Length" "300" wideLists
    ["(18446744073709551625, 18446744073709551625, 0, 0, 16, 21, 16)",
     "(18446744073709551627, 18446744073709551627, 0, 0, 19, 25, 19)"]
  checkSpan "TailLength" "300" wideLists
    ["(9223372036854775814, 9223372036854775814, 0, 0, 9, 14, 9)",
     "(9223372036854775815, 9223372036854775815, 0, 0, 10, 16, 10)"]
  -- Retain the length as the next record's countdown.
  compareTime "SavedLength" (spinLoop ++
    ["step ((s,_),(_,i)) = (length (forest i),spin s 0)"]) "2"
  -- A numeric suffix contributes zero to the sum, but each addition
  -- still pays for the result's limbs. Wide predecessors cost extra.
  compileSpine "SumList" ["total [] a = a","total (x:xs) a = total xs (extendTree a x)",
                          "step (_, (s,i)) = (s,total (forest i) emptyTree)"]
  let sums = ["1000000000000","(7,1000000000000)","[9223372036854775807,1,0,1]",
              "(9223372036854775808,1000000000000)","9223372036854775811"]
  forecast "SumList" "60" "42" "1" sums
    ["(1000000000003, 5, 2)","(1000000000004, 6, 2)","(7, 12, 5)",
     "(1000000000004, 10, 1000000000003)","(9223372036854775814, 9, 5)"]
  checkSpan "SumList" "300" sums
    ["(1000000000003, 1000000000003, 0, 0, 2, 5, 2)",
     "(1000000000004, 1000000000004, 0, 0, 2, 6, 2)",
     "(7, 7, 0, 0, 5, 13, 5)",
     "(1000000000004, 1000000000004, 0, 0, 1000000000003, 1000000000009, 1000000000003)",
     "(9223372036854775814, 9223372036854775814, 0, 0, 5, 10, 5)"]
  let ones = "[" ++ concat (replicate 999 "1,") ++ "1]"
  forecast "SumList" "3500" "42" "4" [ones] ["(1003, 1005, 2)"]
  checkSpan "SumList" "3500" [ones] ["(1003, 1003, 0, 0, 2, 1005, 2)"]
  -- With the cursor second, retain the exact sum for the next record.
  compareTime "SavedSum" (spinLoop ++
    ["total a [] = a","total a (x:xs) = total (extendTree a x) xs",
     "step ((s,_),(_,i)) = (total emptyTree (forest i),spin s 0)"]) "12"
  cheap "SavedSum" "12" "(7,1000000000000)\n[[1,2,3],7]\n0" "1000000000006\n14\n15"
  -- A right fold saves the head and a zero tag. The first nonzero
  -- head makes every subsequent push cost two ordinary cells.
  compileSpine "RightSum" ["total [] = emptyTree","total (x:xs) = extendTree (total xs) x",
                           "step (_, (s,i)) = (s,total (forest i))"]
  let runs = ["1000000000000","(7,1000000000000)","4611686018427387904"]
  forecast "RightSum" "40" "42" "1" runs
    ["(2000000000003, 5, 2)","(2000000000005, 2000000000008, 2000000000004)",
     "(9223372036854775811, 6, 3)"]
  checkSpan "RightSum" "300" runs
    ["(2000000000003, 2000000000003, 0, 0, 2, 5, 2)",
     "(2000000000005, 2000000000005, 0, 0, 2000000000004, 2000000000008, 2000000000004)",
     "(9223372036854775811, 9223372036854775811, 0, 0, 3, 6, 3)"]
  -- The all-zero stack reaches two limb thresholds. A leading one
  -- keeps it ordinary even with the same wide numeric suffix.
  forecast "RightSum" "40" "42" "1" wideLists
    ["(18446744073709551625, 13, 18446744073709551647)",
     "(18446744073709551627, 18446744073709551634, 18446744073709551629)"]
  let foldSum = "foldr (flip extendTree) emptyTree (forest i)"
  compileSpine "FoldSum" ["step (_, (s,i)) = (s," ++ foldSum ++ ")"]
  forecast "FoldSum" "40" "42" "1" runs
    ["(2000000000003, 6, 3)","(2000000000005, 2000000000009, 2000000000005)",
     "(9223372036854775811, 7, 4)"]
  checkSpan "FoldSum" "300" runs
    ["(2000000000003, 2000000000003, 0, 0, 3, 6, 3)",
     "(2000000000005, 2000000000005, 0, 0, 2000000000005, 2000000000009, 2000000000005)",
     "(9223372036854775811, 9223372036854775811, 0, 0, 4, 7, 4)"]
  compareTime "SavedFold" (spinLoop ++ ["step ((s,_),(_,i)) = (" ++ foldSum ++ ",spin s 0)"]) "16"
  cheap "SavedFold" "16" "(7,1000000000000)\n[[1,2,3],7]\n0" "2000000000007\n16\n15"
  -- Either argument can be the counter. With the accumulator first,
  -- a zero seed still needs two argument links for a positive rank.
  compile ["compile","Count.tel","--emit","native-cost"]
  forecast "Count" "32" "42" "1" ["0","1000","1000000000000"]
    ["(3, 5, 2)","(1003, 6, 3)","(1000000000003, 6, 3)"]
  forecast "Count" "32" "0" "4" ["0","1000000000000"]
    ["[3, 1]","(1000000000003, 3, 2)"]
  forecast "Count" "500" "9223372036854775808" "1" ["1"] ["(4, 12, 7)"]
  -- The first call supplies a predicate and one arm's output. Only
  -- the call inside the other arm may skip the actual recurrence.
  writeFile "Modular.tel" (unlines
    [ "go 0 x = x", "go k x = go (k-1) ((x * x + k) % 11)"
    , "step ((s,n),_) = let r = go 1 s in (s,if r == 5 then go n r else r)" ])
  compile ["compile","Modular.tel","--emit","native-cost"]
  forecast "Modular" "100" "2" "1" ["1000000000000"] ["(1000000000006, 8, 5)"]
  forecast "Modular" "100" "0" "1" ["1"] ["(4, 2, 1)"]
  checkCost "42" "1" ["0","1","2","[7]","12","24","100"]
    ["(3, 4, 1)","(3, 5, 2)","(7, 7, 6)","(3, 5, 1)","(931, 27, 930)",
     "(300099, 51, 300098)","(2292591376055268336403, 407, 3438887064082902504602)"]
  checkCost "0" "1" ["0","24"] ["[3, 1]","(300099, 48, 300097)"]
  checkCost "42" "4" ["24"] ["(300099, 300101, 300098)"]
  -- The map driver and its extracted callback both use the ordinary
  -- recurrence. Each Fibonacci call releases its stack between lanes.
  fibStep "MapFib" "(s,map f [n,n+1,n+2,n+3])" "128"
  compile ["compile","MapFib.tel","--emit","native-cost"]
  forecast "MapFib" "600" "42" "1" ["0","18","24"]
    ["(33, 26, 31)","(158417, 65, 158418)","(2842593, 77, 2842594)"]
  forecast "MapFib" "600" "42" "4" ["24"] ["(2842593, 2842597, 2842594)"]
  -- Each lane contributes its own span and depth inside the map forks.
  -- Even the largest forecast must fit without expanding those call trees.
  compile ["compile","MapFib.tel","--emit","native-span"]
  parallel <- readProcessWithExitCode "./MapFib.native-span"
    ["--state","42","--jobs","4","--instructions","2000"] "0\n18\n24\n"
  let reports = unlines
        [ "(33, 16, 6, 5, 538, 33, 30)"
        , "(158417, 52, 39602, 23, 158926, 158421, 158418)"
        , "(2842593, 64, 710646, 29, 2843102, 2842597, 2842594)" ]
  unless (parallel == (ExitSuccess,reports,"")) (fail (show parallel))
  mapped <- readProcessWithExitCode "./MapFib"
    ["--state","42","--jobs","1","--instructions","2842593","--cells","77"] "24\n"
  unless (mapped == (ExitSuccess,"[46368, 75025, 121393, 196418]\n","")) (fail (show mapped))
  -- Two complete batches. A larger countdown changes each lane's
  -- serial work, leaving the fork schedule and immediate allocation fixed.
  compareTime "MapCalls" (spinLoop ++
    ["step (_, (s,i)) = (s,map (spin (readNat 0 i)) [1,2,3,4,5,6,7,8])"]) "2"
  compile ["compile","MapCalls.tel","--emit","native-cost"]
  compile ["compile","MapCalls.tel","--emit","native-span"]
  let counts = ["0","1000","1000000000000"]
  forecast "MapCalls" "3000" "42" "4" counts
    ["(38, 54, 51)","(8038, 62, 59)","(8000000000038, 62, 59)"]
  lanes <- readProcessWithExitCode "./MapCalls.native-span"
    ["--state","42","--jobs","4","--instructions","3000"] (unlines counts)
  let laneReports = unlines
        [ "(38, 20, 6, 3, 559, 54, 51)"
        , "(8038, 2020, 6, 3, 567, 62, 59)"
        , "(8000000000038, 2000000000020, 6, 3, 567, 62, 59)" ]
  unless (lanes == (ExitSuccess,laneReports,"")) (fail (show lanes))
  -- The next countdown observes the exact result, even for native-time.
  writeFile "Advance.tel" (unlines
    [ "go x 0 = x", "go x n = go (5+x) (n-1)"
    , "step ((s,n),_) = let r = go n s in (r,r)" ])
  compile ["compile","Advance.tel","--emit","native-time"]
  compile ["compile","Advance.tel","--emit","native-cost"]
  advanced <- readProcessWithExitCode "./Advance.native-time"
    ["--state","1000000000000","--instructions","2"] "5\n0\n"
  unless (advanced == (ExitSuccess,"1000000000003\n5000000000008\n","")) (fail (show advanced))
  forecast "Advance" "32" "1000000000000" "1" ["5","0"]
    ["(1000000000003, 6, 3)","(5000000000008, 6, 3)"]
  forM_ [("42","51"),("0","48")] $ \(state,cells) -> do
    result <- readProcessWithExitCode "./Two"
      ["--state",state,"--jobs","1","--cells",cells,"--instructions","300099"] "24\n"
    unless (result == (ExitSuccess,"46368\n","")) (fail (show result))
  -- Output arithmetic and duplicating a value add no visits. Two
  -- independent calls share one window routine but pay for both runs.
  fibStep "Wrapped" "(s,1 + f n)" "22"
  cheap "Wrapped" "14" "12" "931"
  fibStep "Shared" "let k = f n in (s,(k,k))" "22"
  fibStep "Both" "(s,f n + f (n+1))" "44"
  cheap "Both" "28" "12" "2437"
  -- Keep the first result while computing the second. Reusing one
  -- result in a pair costs a link but no extra call.
  forM_ [("Wrapped","39","2585","(16723, 39, 16722)"),
         ("Shared","40","(2584, 2584)","(16723, 40, 16723)"),
         ("Both","42","6765","(43781, 42, 43779)")] $ \(name,cells,value,report) -> do
    compile ["compile",name ++ ".tel","--emit","native-cost"]
    forecast name "80" "42" "1" ["18"] [report]
    result <- readProcessWithExitCode ("./" ++ name)
      ["--state","42","--jobs","1","--cells",cells] "18\n"
    unless (result == (ExitSuccess,value ++ "\n","")) (fail (show (name,result)))
  forecast "Both" "80" "42" "4" ["18"] ["(43781, 43782, 43779)"]
  -- Inside a loop the two calls have the same invariant price.
  -- Evaluate it once, count it twice, and skip it for zero iterations.
  compareTime "Batches" (fib ++
    [ "go 0 x = x", "go k x = go (k-1) (x + f 18 + f 18)"
    , "step (_, (s,i)) = (s,go (readNat 0 i) 0)" ]) "21"
  cheap "Batches" "2" "0" "3"
  cheap "Batches" "21" "1000000000000" "33445000000000003"
  compile ["compile","Batches.tel","--emit","native-cost"]
  forecast "Batches" "30" "42" "1" ["0"] ["(3, 4, 1)"]
  forecast "Batches" "60" "42" "1" ["1","48","1000000000000"]
    ["(33448, 41, 33444)","(1605363, 41, 1605218)","(33445000000000003, 41, 33442000000000002)"]
  forecast "Batches" "60" "42" "4" ["48"] ["(1605363, 1605221, 1605218)"]
  -- Repeating a closed pair adds to span and keeps its nesting depth.
  compile ["compile","Batches.tel","--emit","native-span"]
  repeated <- readProcessWithExitCode "./Batches.native-span"
    ["--state","42","--jobs","4","--instructions","1000"] "0\n1\n48\n1000000000000\n"
  let batches = unlines
        [ "(3, 3, 0, 0, 1, 4, 1)"
        , "(33448, 40, 8361, 18, 33952, 33447, 33444)"
        , "(1605363, 1779, 401328, 18, 1605726, 1605221, 1605218)"
        , "(33445000000000003, 37000000000003, 8361000000000000, 18, 33442000000000510, 33442000000000005, 33442000000000002)" ]
  unless (repeated == (ExitSuccess,batches,"")) (fail (show repeated))
  batch <- readProcessWithExitCode "./Batches"
    ["--state","42","--jobs","1","--cells","41","--instructions","1605363"] "48\n"
  unless (batch == (ExitSuccess,"248064\n","")) (fail (show batch))
  -- The extra parameter is invariant within a call but changes between
  -- records. Its demand must propagate through both enclosing loops.
  compareTime "Chain" (spinLoop ++
    [ "inner 0 y a = a", "inner k y a = inner (k-1) y (spin y a)"
    , "outer 0 y a = a", "outer k y a = outer (k-1) y (inner 5 y a)"
    , "step ((s,n),_) = (s+1,outer n s 0)" ]) "3"
  -- Mix a fixed cost with a different cost for each iteration.
  compareTime "Vary" (spinLoop ++
    [ "go 0 x = x", "go k x = go (k-1) (spin k x + spin 3 x)"
    , "step ((s,n),_) = (s,go n 0)" ]) "24"
  -- A changing accumulator is unsafe to hoist, even when it is a
  -- parameter and the outer loop still has a simple countdown.
  compareTime "Drift" (spinLoop ++
    [ "go 0 a = a", "go k a = go (k-1) (1 + spin a 0)"
    , "step ((s,n),_) = (s,go n s)" ]) "50000"
  compareTime "UniformMap" (spinLoop ++
    ["step ((s,n),_) = (s,map (spin n) [1,2,3,4,5,6,7,8])"]) "2"
  cheap "UniformMap" "2" "1000000000000" "8000000000038"
  compareTime "Widths"
    ["step (_, (s,i)) = (s,map (\\x -> length (forest x)) (forest i))"] "24"
  cheap "Widths" "13" "[5,2,1,2,3,4,3,2,9]" "105"
  -- The first call supplies a real value, the second only its cost.
  -- Both kinds of call target the same recursive component.
  fibStep "Branch" "(s,if f (n%5) == 1 then f n else 1 + f (n+1))" "2000"
  -- The predicate is a call. Charge it once, then only the chosen
  -- arm. The worker count changes the reserve, not the path.
  compile ["compile","Branch.tel","--emit","native-cost"]
  forecast "Branch" "80" "42" "1" ["1","18","24"]
    ["(5, 6, 3)","(27069, 42, 27067)","(485589, 54, 485587)"]
  forecast "Branch" "80" "42" "4" ["18"] ["(27069, 27070, 27067)"]
  let branchCost name body = do
        let file = name ++ ".tel"
        writeFile file (unlines (fib ++ spinLoop ++
          ["step (_, (s,i)) = let n = readNat 0 i in " ++ body]))
        compile ["compile",file,"--emit","native-cost"]
  branchCost "Guarded" "(s,if n < 2 then 0 else f n)"
  forecast "Guarded" "48" "42" "1" ["0","18","24"]
    ["(1, 4, 1)","(16723, 39, 16722)","(300099, 51, 300098)"]
  branchCost "Skipped" "(s,if n < 2 then f 24 else spin 1000000 n)"
  forecast "Skipped" "48" "42" "1" ["0"] ["(300099, 51, 300098)"]
  branchCost "Selected" "let a = if n < 2 then 1 else if n < 6 then f n else f (n-1) in (s,f a + a)"
  forecast "Selected" "60" "42" "1" ["0","4","7"]
    ["(3, 5, 2)","(29, 12, 27)","(185, 20, 183)"]
  fibStep "Live" "let k = f (readNat 0 s % 5) in (k+n,f (n+k))" "2000"
  -- A solved call only needs its rank. Its accumulator still costs a
  -- Fibonacci call, but forcing the Fibonacci value would hit the limit.
  compareTime "NonRank" (fib ++
    [ "go 0 a = a", "go n a = go (n-1) (a+1)"
    , "step (_, (s,i)) = let n = readNat 0 i in (s,go n (f n))" ]) "22"
  compareTime "Repeated"
    [ "f n decreasing n", "f n = if n < 4 then 1 else f (n-2) + f (n-3) + f (n-2)"
    , "step (_, (s,i)) = (s,f (readNat 0 i))" ] "20"
  -- Dropping the answer here would corrupt the next record's cost.
  compareTime "Saved"
    [ "f 0 a = a", "f n a = f (n-1) (a+1)"
    , "step (_, (s,i)) = let r = f (readNat 0 s) (readNat 0 i) in (r,r)" ] "50000"
  compareTime "Halves"
    [ "f n decreasing n", "f n = if n < 2 then n else f (n/2) + f (n-n/2)"
    , "step (_, (s,i)) = (s,f (readNat 0 i))" ] "50000"

main :: IO ()
main = withScratch $ \dir -> do
  withScratch compilerTests
  terminalTests dir
  withScratch streamContracts
  contentStore dir
  proofStore dir
  analysisStore dir
  equivalenceGraph dir
  proofOptimization dir
  typedTests dir
  let counter = "examples/counter.tel"
      run = ["stream",counter]
      arena = ["--backend","arena"]
      host = run ++ arena
      failure = ExitFailure 1
      reject flags msg = check (run ++ flags) "1\n" failure "" [msg]
      refuse flags input reason result =
        check (host ++ flags) input failure result ["line 2 (" ++ reason ++ ")"]
      saved = dir </> "counter.core"
      echo = dir </> "echo.tel"
      sizes = dir </> "sizes.core"
      spin = dir </> "spin.core"
      bad = dir </> "bad.core"
  writeFile bad "-- comment\n\nstep = id | zero\n"
  forM_ [["stream",bad],["eval",bad,"0"]] $ \args ->
    check args "" failure "" [bad ++ ":3:11: unexpected character '|'"]
  -- Exercise the real build artifact, the default arena and both
  -- placements of backend selection.
  (code,_,err) <- readProcessWithExitCode "telomare"
    ["build",counter,"-o",dir,"--model","digits","--schema","allocation"] ""
  unless (code == ExitSuccess && null err) (fail (show (code,err)))
  cost <- readFile (dir </> "counter.cost.core")
  unless ("-- newlang-cost 1 digits allocation" `isPrefixOf` cost) (fail "cost metadata")
  forM_ [counter,saved] $ \file -> do
    check ["arena-cost",file,"5","7"] "" ExitSuccess (unlines
      ["forecast arena-dispatch-v1","dispatch-work 11","dispatch-cells 5",
       "dispatch-instructions 7","entry-cells 3","fresh-cells 2",
       "capacity-cells 5","bank-words 1","output-bytes 2"]) []
    forM_ [[],["--backend","interpreter"],arena] $ \backend ->
      check (["stream",file,"--state","5"] ++ backend) "1\n2\n3" ExitSuccess "6\n8\n11\n" []
    check (["stream"] ++ arena ++ [file]) " \t\r\n1\r\n\r\n 2\r\n3" ExitSuccess "1\n3\n6\n" []
    check ["stream",file] "1\n[\n2" failure "1\n" ["line 2 (InvalidSyntax)"]
  check (run ++ ["--instructions","0"]) "1" failure "" ["InstructionLimit"]
  streaming host
  check ["arena-cost",counter,"[","1"] "" failure "" ["cannot parse value"]
  check ["arena-cost",counter,"0"] "" failure "" ["usage"]
  -- A lone CR is whitespace and counts toward the input limit. It must
  -- not be repeated on the next refill at EOF.
  finished <- timeout 5000000 (check host "1\r" ExitSuccess "1\n" [])
  unless (finished == Just ()) (fail "reader stalled on final CR")
  refuse ["--input-bytes","1"] "1\r\n2\r" "InputLimit" "1\n"
  refuse ["--input-bytes","4"] ("1\n" ++ replicate 100000 '9' ++ "\r\n2") "InputLimit" "1\n3\n"
  check (run ++ ["--backend","interpreter","--measure","--cost","--model","digits","--schema","allocation"])
    "1\n" ExitSuccess "1\n" ["bound:","allocation","measured:","digits model"]
  check (run ++ ["--backend","interpreter","--budget","0"]) "1\n" ExitSuccess "" ["exceeds the budget"]
  forM_ [("gcd","(12, 18)","6"),("sumlist","[1, 2, 3]","6"),
         ("tree","2","1"),("shapes","0","0")] $ \(name,input,output) ->
    check (["stream","examples/" ++ name ++ ".tel"] ++ arena) input ExitSuccess (output ++ "\n") []

  writeFile echo "step (_, (s, i)) = let unused = 3 in (s, i)\n"
  check (["stream",echo] ++ arena ++ ["--input-bytes","4"]) "\"é\"\n\"漢\"\n9"
    failure "(233, 0)\n9\n" ["warning: unused","line 2 (InputLimit)"]
  let jobs = ["--jobs","3"]
      independent = ["stream",echo] ++ jobs
      ordered = concat (replicate 12 "14\n1\n2\n0\n")
  reject ["--jobs","0"] "--jobs"
  streaming (host ++ jobs)
  check (["stream","test/cases/ok_map_chain.tel"] ++ jobs ++ ["--state","[2,3]"])
    (concat (replicate 16 "[0,1,2,3]\n2\n")) ExitSuccess
    (concat (replicate 16 "(1, 1, 2)\n[1, 1]\n")) []
  check (["stream","test/cases/ok_map_square.tel"] ++ jobs)
    (concat (replicate 16 "[1,2,3]\n2\n")) ExitSuccess
    (concat (replicate 16 "[4, 7, 12]\n[3, 3]\n")) []
  check (run ++ jobs ++ ["--state","5"]) "1\n2\n3" ExitSuccess "6\n8\n11\n" []
  check (["stream","test/cases/ok_fib.tel"] ++ jobs) ordered ExitSuccess
    (concat (replicate 12 "377\n1\n1\n0\n")) ["warning:"]
  -- Sharing must preserve the tape's refusal and the next record,
  -- including when records are dispatched across independent sessions.
  let fib = "test/cases/ok_fib.tel"
  (built,_,_) <- readProcessWithExitCode "telomare" ["build",fib,"-o",dir] ""
  unless (built == ExitSuccess) (fail "build Fibonacci")
  forM_ [fib,dir </> "ok_fib.core"] $ \file ->
    check (["stream",file,"--instructions","149"] ++ jobs) "2\n3\n2\n"
      failure "1\n1\n" ["line 2 (InstructionLimit)"]
  check (independent ++ ["--input-bytes","4"])
    ("\t\r\n\"é\"\r\n\"漢\"\n" ++ replicate 100000 '9' ++ "\n9") failure "(233, 0)\n9\n"
    ["line 3 (InputLimit)","line 4 (InputLimit)"]
  check (independent ++ ["--output-bytes","1"]) "1\n10\n3" failure "1\n3\n" ["line 2 (OutputLimit)"]
  check independent "1\n[\n2\n" failure "1\n" ["line 2 (InvalidSyntax)"]
  writeFile echo "step (_, (s, i)) = (s, extendTree s i)\n"
  exchangeLines "2" independent
  fatalOpenPipe independent
  check (independent ++ ["--state","10"]) "1\n2\n3" ExitSuccess "11\n12\n13\n" []
  writeFile echo "step (_, (s, i)) = if isPair i then (s, i) else (natTree 1, s)\n"
  check independent "0\n0\n0" ExitSuccess "0\n1\n1\n" []
  writeFile sizes "step = <snd;snd, fst;fst>\n"
  let resume s = ["stream",sizes,"--state",s] ++ arena
  check (resume "[1,2]") "[3,4]\n0" ExitSuccess "5\n9\n" []
  check (resume "18446744073709551616") "1" ExitSuccess "18446744073709551616\n" []
  check (resume "(18446744073709551615,0)" ++ ["--bank-words","1"])
    "1" failure "" ["initialization failed","ScratchExhausted"]
  forM_ [(["--state","["],"InvalidSyntax"),(["--state","12","--input-bytes","1"],"InputLimit"),
         (["--state","[1,2]","--cells","1"],"InputTooLarge")] $ \(flags,reason) ->
    check (host ++ flags) "1" failure "" ["initialization failed",reason]

  -- Every refusal must leave the running total unchanged, including
  -- failures with an unread suffix and failures after reading the LF.
  refuse ["--input-bytes","3"] "1\n \t 9unread\n2" "InputLimit" "1\n3\n"
  refuse ["--parse-slots","2"] "1\n[1,2,3]\n2" "ParseStackFull" "1\n3\n"
  refuse ["--cells","8"] "1\n[1,2,3,4,5,6]\n2" "Exhausted" "1\n3\n"
  refuse ["--cells","8"] "1\n[1,2,3,4,5,6,7,8,9]\n2" "InputTooLarge" "1\n3\n"
  refuse ["--bank-words","1"] "1\n18446744073709551616\n2" "ScratchExhausted" "1\n3\n"
  refuse ["--output-bytes","1"] "1\n12\n2" "OutputLimit" "1\n3\n"
  refuse [] "1\n[\n2" "InvalidSyntax" "1\n"
  writeFile spin "step = <snd;snd,<snd;snd,snd;fst>;iter(<zero,id>;snd)>\n"
  check (["stream",spin] ++ arena ++ ["--instructions","50"]) "3\n999\n1" failure
    "0\n3\n" ["line 2 (InstructionLimit)"]
  check (host ++ ["--input-bytes","1"]) (replicate 100000 ' ' ++ "\n2") ExitSuccess "2\n" []
  check (host ++ ["--instructions","0"]) "1" failure "" ["InstructionLimit"]
  check (host ++ ["--input-bytes","0"]) "\t\n" ExitSuccess "" []
  forM_ [["--cost"],["--measure"],["--budget","3"],["--model","digits"],["--schema","standard"]] $
    \flags -> do
      reject flags "requires --backend interpreter"
      reject (arena ++ flags) "requires --backend interpreter"
  forM_ ["--jobs","--cells","--bank-words","--input-bytes","--parse-slots","--output-bytes","--instructions"] $
    \flag -> do
      reject ["--backend","interpreter",flag,"2"] "requires --backend arena"
      reject (arena ++ [flag,"-1"]) flag
      reject (arena ++ [flag,replicate 40 '9']) flag
      reject (arena ++ [flag]) "missing value"
  reject (arena ++ ["--bank-words","0"]) "--bank-words"
  reject (arena ++ arena) "duplicate option"
  reject ["--backend","other"] "unknown backend"
  reject ["--backend","--cost"] "missing value"
  reject ["--backend"] "missing value"
  reject ["--unknown"] "unknown option"
  forM_ [["check",counter],["build",counter],["eval",saved,"1"],["ir",counter]] $ \args ->
    check (args ++ arena) "" failure "" ["option"]
  putStrLn "CLI backend selection, initialization, framing and refusal checks passed"
  -- Checked sessions share the reader and commit discipline. A completed
  -- demand is independent of both host reservation and prediction fuel.
  let checked = ["--checked"]
      caps work space bytes = checked ++ ["--max-work",work,"--max-space",space,"--array-bytes",bytes]
      ample = caps "100000" "100000" "16000000"
      checkedHost = run ++ ample
      model = "arena-requirements-draft1"
      wide = "1\n18446744073709551616\n2"
      refusal flags reason = check (checkedHost ++ flags) wide failure "1\n3\n" ["line 2 (" ++ reason]
      spinRun = ["stream",spin]
      series = "1\r\n \t\r\n20\n2"
  streaming checkedHost
  streaming (checkedHost ++ ["--jobs","3"])
  check (["stream","test/cases/ok_map_add.tel"] ++ ample ++ ["--show-demand"])
    "[1,2]\n" ExitSuccess "[8, 9]\n" ["arena line 1 " ++ model,"instructions=79 "]
  forM_ [counter,saved] $ \file -> do
    check (["stream"] ++ ample ++ [file,"--state","5"]) "1\r\n2\n3" ExitSuccess "6\n8\n11\n" []
    check (["stream",file] ++ caps "11" "370" "5461357" ++ ["--state","5","--show-demand"])
      "7" ExitSuccess "12\n" ["arena line 1 " ++ model ++ " work=11 space=370 instructions=7 fresh-cells=2 capacity-cells=5 bank-words=1"]
    check (["stream",file] ++ caps "11" "370" "5461356" ++ ["--state","["])
      "1" failure "" ["initialization failed (ArraysRequired 5461357)"]
  check (checkedHost ++ ["--state","["]) "1" failure "" ["SeedFailure InvalidSyntax"]
  check (run ++ caps "10" "370" "16000000" ++ ["--state","5"]) "7" failure "" ["declined [Work]"]
  check (run ++ caps "11" "369" "16000000" ++ ["--state","5"]) "7" failure "" ["declined [Space]"]
  check (run ++ caps "0" "0" "16000000" ++ ["--instructions","0"]) "7" failure ""
    ["declined [Work,Space,Instructions] " ++ model]
  check (spinRun ++ caps "13" "377" "16000000") series failure "0\n1\n"
    ["line 3 (declined [Work] " ++ model ++ " work=67"]
  check (spinRun ++ ample ++ ["--prediction-fuel","30"]) series failure "0\n1\n"
    ["line 3 (prediction incomplete OutOfFuel)"]
  check (spinRun ++ ample ++ ["--instructions","12"]) series failure "0\n1\n"
    ["line 3 (declined [Instructions]"]
  check (checkedHost ++ ["--prediction-fuel","0"]) "1" failure "" ["prediction incomplete OutOfFuel)"]
  check (checkedHost ++ ["--input-bytes","3"]) "1\n \t 9unread\n2" failure "1\n3\n" ["line 2 (staging failed InputLimit)"]
  check checkedHost "1\n[\n2" failure "1\n" ["line 2 (InvalidSyntax)"]
  refusal ["--output-bytes","1"] ("execution failed OutputLimit " ++ model)
  refusal ["--prediction-cells","6"] "prediction incomplete StorageFull)"
  refusal ["--prediction-words","1"] "prediction incomplete TooWide)"
  refusal ["--cells","9","--prediction-cells","16"] "declined [Cells]"
  check (checkedHost ++ ["--prediction-cells","8"]) "1\n[1,2,3,4,5,6,7,8,9]\n2"
    failure "1\n3\n" ["prediction incomplete SnapshotTooLarge"]
  check (run ++ caps (replicate 40 '9') "1000" "16000000") "1" ExitSuccess "1\n" []
  reject ["--backend","interpreter","--checked"] "requires --backend arena"
  reject ["--checked"] "requires --max-work"
  reject ["--cells","2","--cost"] "requires --backend interpreter"
  check (host ++ ample) "1" ExitSuccess "1\n" []
  reject (checked ++ ["--checked"]) "duplicate option"
  reject (arena ++ ample ++ ["--budget","1"]) "requires --backend interpreter"
  reject (arena ++ ["--show-demand"]) "requires --checked"
  reject checked "requires --max-work"
  reject (checked ++ ["--max-work","1"]) "requires --max-space"
  reject (checked ++ ["--max-work","1","--max-space","2"]) "requires --array-bytes"
  reject (caps "-1" "2" "3") "--max-work requires"
  reject (caps "1" "no" "3") "--max-space requires"
  reject (caps "1" "2" "-3") "--array-bytes requires"
  forM_ ["--prediction-cells","--prediction-words","--prediction-fuel"] $ \flag -> do
    reject (arena ++ [flag,"1"]) "requires --checked"
    reject (ample ++ [flag,"-1"]) flag
    reject (ample ++ [flag,replicate 40 '9']) flag
  reject (ample ++ ["--prediction-words","0"]) "--prediction-words"
  putStrLn "Checked arena CLI limits, reports, framing and rollback passed"
