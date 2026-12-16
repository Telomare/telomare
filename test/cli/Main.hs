module Main (main) where

import Control.Exception (bracket)
import Control.Monad (forM_, unless)
import Data.List (isInfixOf, isPrefixOf)
import System.Directory
import System.Exit
import System.FilePath ((</>))
import System.IO
import System.Process (CreateProcess(..), StdStream(CreatePipe), proc,
                       readProcessWithExitCode, waitForProcess, withCreateProcess)
import System.Timeout (timeout)
import Typed (typedTests)

withScratch :: (FilePath -> IO a) -> IO a
withScratch = bracket make removeDirectoryRecursive
  where
    make = do
      tmp <- getTemporaryDirectory
      (path,h) <- openTempFile tmp "newlang-cli"
      hClose h
      removeFile path
      createDirectory path
      pure path

check :: [String] -> String -> ExitCode -> String -> [String] -> IO ()
check args input status output messages = do
  actual@(code,out,err) <- readProcessWithExitCode "newlang" args input
  let diagnostics = if null messages then null err else all (`isInfixOf` err) messages
  unless (code == status && out == output && diagnostics) $
    fail (show args ++ " expected " ++ show (status,output,messages) ++ " got " ++ show actual)

-- Keep stdin open until both replies arrive. A whole-input reader would
-- block here, as would a reader waiting for a full buffer on the pipe.
streaming :: [String] -> IO ()
streaming = exchangeLines "3"

exchangeLines :: String -> [String] -> IO ()
exchangeLines second args = do
  let command = (proc "newlang" args) {std_in=CreatePipe, std_out=CreatePipe}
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
  let command = (proc "newlang" args) {std_in=CreatePipe, std_err=CreatePipe}
  withCreateProcess command $ \input _ errors child -> case (input,errors) of
    (Just src,Just err) -> do
      hPutStrLn src "["
      hFlush src
      status <- timeout 5000000 (waitForProcess child)
      unless (status == Just (ExitFailure 1)) (fail ("fatal pipe " ++ show status))
      msg <- hGetLine err
      unless ("line 1 (InvalidSyntax)" `isInfixOf` msg) (fail msg)
    _ -> fail "missing CLI pipe"


main :: IO ()
main = withScratch $ \dir -> do
  typedTests dir
  let counter = "examples/counter.surface"
      run = ["run",counter]
      arena = ["--backend","arena"]
      host = run ++ arena
      failure = ExitFailure 1
      reject flags msg = check (run ++ flags) "1\n" failure "" [msg]
      refuse flags input reason result =
        check (host ++ flags) input failure result ["line 2 (" ++ reason ++ ")"]
      saved = dir </> "counter.core"
      echo = dir </> "echo.surface"
      sizes = dir </> "sizes.core"
      spin = dir </> "spin.core"
  -- Exercise the real build artifact, the default arena and both
  -- placements of backend selection.
  (code,_,err) <- readProcessWithExitCode "newlang"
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
      check (["run",file,"--state","5"] ++ backend) "1\n2\n3" ExitSuccess "6\n8\n11\n" []
    check (["run"] ++ arena ++ [file]) " \t\r\n1\r\n\r\n 2\r\n3" ExitSuccess "1\n3\n6\n" []
    check ["run",file] "1\n[\n2" failure "1\n" ["line 2 (InvalidSyntax)"]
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
    check (["run","examples/" ++ name ++ ".surface"] ++ arena) input ExitSuccess (output ++ "\n") []

  writeFile echo "step (_, (s, i)) = let unused = 3 in (s, i)\n"
  check (["run",echo] ++ arena ++ ["--input-bytes","4"]) "\"é\"\n\"漢\"\n9"
    failure "(233, 0)\n9\n" ["warning: unused","line 2 (InputLimit)"]
  let jobs = ["--jobs","3"]
      independent = ["run",echo] ++ jobs
      ordered = concat (replicate 12 "14\n1\n2\n0\n")
  reject ["--jobs","0"] "--jobs"
  streaming (host ++ jobs)
  check (["run","test/cases/ok_map_chain.surface"] ++ jobs ++ ["--state","[2,3]"])
    (concat (replicate 16 "[0,1,2,3]\n2\n")) ExitSuccess
    (concat (replicate 16 "(1, 1, 2)\n[1, 1]\n")) []
  check (["run","test/cases/ok_map_square.surface"] ++ jobs)
    (concat (replicate 16 "[1,2,3]\n2\n")) ExitSuccess
    (concat (replicate 16 "[4, 7, 12]\n[3, 3]\n")) []
  check (run ++ jobs ++ ["--state","5"]) "1\n2\n3" ExitSuccess "6\n8\n11\n" []
  check (["run","test/cases/ok_fib.surface"] ++ jobs) ordered ExitSuccess
    (concat (replicate 12 "377\n1\n1\n0\n")) ["warning:"]
  -- Sharing must preserve the tape's refusal and the next record,
  -- including when records are dispatched across independent sessions.
  let fib = "test/cases/ok_fib.surface"
  (built,_,_) <- readProcessWithExitCode "newlang" ["build",fib,"-o",dir] ""
  unless (built == ExitSuccess) (fail "build Fibonacci")
  forM_ [fib,dir </> "ok_fib.core"] $ \file ->
    check (["run",file,"--instructions","149"] ++ jobs) "2\n3\n2\n"
      failure "1\n1\n" ["line 2 (InstructionLimit)"]
  check (independent ++ ["--input-bytes","4"])
    ("\t\r\n\"é\"\r\n\"漢\"\n" ++ replicate 100000 '9' ++ "\n9") failure "(233, 0)\n9\n"
    ["line 3 (InputLimit)","line 4 (InputLimit)"]
  check (independent ++ ["--output-bytes","1"]) "1\n10\n3" failure "1\n3\n" ["line 2 (OutputLimit)"]
  check independent "1\n[\n2\n" failure "1\n" ["line 2 (InvalidSyntax)"]
  writeFile echo "step (_, (s, i)) = (s, rawAdd s i)\n"
  exchangeLines "2" independent
  fatalOpenPipe independent
  check (independent ++ ["--state","10"]) "1\n2\n3" ExitSuccess "11\n12\n13\n" []
  writeFile echo "step (_, (s, i)) = if isPair i then (s, i) else (rawNat 1, s)\n"
  check independent "0\n0\n0" ExitSuccess "0\n1\n1\n" []
  writeFile sizes "step = <snd;snd, fst;fst>\n"
  let resume s = ["run",sizes,"--state",s] ++ arena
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
  check (["run",spin] ++ arena ++ ["--instructions","50"]) "3\n999\n1" failure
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
      spinRun = ["run",spin]
      series = "1\r\n \t\r\n20\n2"
  streaming checkedHost
  streaming (checkedHost ++ ["--jobs","3"])
  check (["run","test/cases/ok_map_add.surface"] ++ ample ++ ["--show-demand"])
    "[1,2]\n" ExitSuccess "[8, 9]\n" ["arena line 1 " ++ model,"instructions=79 "]
  forM_ [counter,saved] $ \file -> do
    check (["run"] ++ ample ++ [file,"--state","5"]) "1\r\n2\n3" ExitSuccess "6\n8\n11\n" []
    check (["run",file] ++ caps "11" "370" "5461357" ++ ["--state","5","--show-demand"])
      "7" ExitSuccess "12\n" ["arena line 1 " ++ model ++ " work=11 space=370 instructions=7 fresh-cells=2 capacity-cells=5 bank-words=1"]
    check (["run",file] ++ caps "11" "370" "5461356" ++ ["--state","["])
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
