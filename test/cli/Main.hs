module Main (main) where

import Control.Exception (bracket)
import Control.Monad (forM_, replicateM, unless, when)
import Data.List (intercalate, isInfixOf, isPrefixOf, sort)
import System.Environment (getArgs, lookupEnv, setEnv, unsetEnv)
import System.Directory
import System.Exit
import System.FilePath ((</>), getSearchPath, searchPathSeparator)
import System.IO
import System.Info (arch, os)
import System.Process (CreateProcess(..), StdStream(CreatePipe,UseHandle), proc,
                       readProcessWithExitCode, waitForProcess, withCreateProcess)
import System.Timeout (timeout)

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
            reply <- timeout 60000000 (hGetLine dst)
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
      status <- timeout 60000000 (waitForProcess child)
      unless (status == Just (ExitFailure 1)) (fail ("fatal pipe " ++ show status))
      msg <- hGetLine err
      unless ("line 1 (InvalidSyntax)" `isInfixOf` msg) (fail msg)
    _ -> fail "missing CLI pipe"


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
      warm = runTests [] ExitSuccess ["tests [cached]","0 compiled, 3 images reused","0 ran, 3 cached, 0 failed"]
  old
  copyFile "examples/surface/CountTests.tel" file
  runTests ["--no-cache"] ExitSuccess ["3 ran, 0 cached, 0 failed"]
  exists <- doesDirectoryExist root
  when exists (fail "--no-cache populated the store")
  runTests [] ExitSuccess ["tests [miss]","modules 3 inferred, 0 reused","module proofs 2 verified, 0 reused","3 compiled, 0 images reused","3 ran, 0 cached, 0 failed"]
  warm
  runTests ["--no-cache"] ExitSuccess ["3 ran, 0 cached, 0 failed"]
  writeFile helper "export (tally)\ntally [] = 0\ntally (_:xs) = 2 + tally xs\n"
  runTests [] failed ["PASS testEmpty [ran]","FAIL testThree [ran]","PASS testSum [cached]",
                      "tests [miss]","modules 1 inferred, 2 reused","module proofs 1 verified, 1 reused",
                      "specializations 2 built, 1 reused","proofs 2 checked, 1 reused",
                      "2 compiled, 1 image reused",
                      "2 ran, 1 cached, 1 failed"]
  runTests [] failed ["FAIL testThree [cached]","0 ran, 3 cached, 1 failed"]
  old
  warm
  writeFile file "export (testRenamed)\nimport Counts\ntestRenamed = tally [2,5,7] == 3\n"
  runTests [] ExitSuccess ["tests [miss]","module proofs 1 verified, 1 reused","0 compiled, 1 image reused","PASS testRenamed [cached]"]
  appendFile file "unrelated x = x + 1\n"
  runTests [] ExitSuccess ["tests [miss]","module proofs 1 verified, 1 reused",
                           "specializations 0 built, 1 reused","proofs 0 checked, 1 reused",
                           "0 compiled, 1 image reused"]
  -- Requirements of a newly added assertion belong only to its binding.
  appendFile file "extra = assert (\\_ -> True) True\n"
  runTests [] ExitSuccess ["specializations 1 built, 1 reused","PASS testRenamed"]
  appendFile file "law wrong = False\n"
  check (["test",file] ++ flags) "" failed "" ["cannot prove"]
  writeFile file "import Counts\ntestRenamed = tally [2,5,7] == 3\n"
  appendFile file "test_bad = 1\n"
  check (["test",file] ++ flags) "" failed "" ["test_bad","must have type Bool"]
  writeFile file "export (x)\nx = 1\ntest_private = True\n"
  runTests [] ExitSuccess ["1 compiled, 0 images reused","PASS test_private [cached]"]
  writeFile file "test_private requires False\ntest_private = True\n"
  check (["test",file] ++ flags) "" failed "" ["(97)"]
  writeFile file "testA = False\ntestB = False\n"
  runTests [] failed ["1 compiled, 1 image reused","FAIL testA","FAIL testB","2 failed"]
  -- Erasing this annotation would give exactly the same term as above.
  writeFile file "test_private = assert (\\_ -> False) True\n"
  check (["test",file] ++ flags) "" failed "" ["cannot prove"]
  writeFile file "x = True\n"
  check (["test",file] ++ flags) "" failed "" ["no tests found"]
  -- A check can supply all module proofs to a later test plan.
  -- The call and its implementation stay identical across this contract edit.
  writeFile file "import Counts\nvia x = keep x\ntestGood = via 2 == 2\ntestOther = True\n"
  let guardAt n = writeFile helper ("keep x requires x > " ++ n ++ "\nkeep x = x\n")
  guardAt "0"
  check (["check",file] ++ flags) "" ExitSuccess "ok\n" ["check [miss]","module proofs 2 verified, 1 reused"]
  runTests [] ExitSuccess ["modules 0 inferred, 3 reused","module proofs 0 verified, 3 reused","PASS testGood"]
  guardAt "1"
  runTests [] ExitSuccess ["specializations 2 built, 1 reused","proofs 1 checked, 2 reused","0 compiled, 2 images reused"]
  guardAt "2"
  forM_ [flags,["--no-cache"]] $ \options ->
    check (["test",file] ++ options) "" failed "" ["(97)","precondition"]
  guardAt "0"
  appendFile helper "law invalid = False\n"
  check (["test",file] ++ flags) "" failed "" ["Counts:","(99)"]
  old
  -- A checksum failure must cause evaluation, even on an otherwise warm run.
  copyFile "examples/surface/CountTests.tel" file
  let results = root </> "artifacts"
  shards <- listDirectory results
  forM_ shards $ \shard -> do
    files <- listDirectory (results </> shard)
    forM_ files $ \f -> writeFile (results </> shard </> f) "true"
  runTests [] ExitSuccess ["tests [miss]","modules 3 inferred, 0 reused","module proofs 2 verified, 0 reused","3 compiled, 0 images reused","3 ran, 0 cached, 0 failed"]
  warm
  -- The public method scheme stays fixed, but changing the grandparent's
  -- law changes which proof the implementation must generate.
  let ancestor rhs = writeFile (dir </> "Ancestor.tel") (unlines
        ["interface Op a where","  act :: a -> a","  law stable x = act x === " ++ rhs])
  writeFile (dir </> "Child.tel") "import Ancestor\ninterface Derived a extends Op a\n"
  writeFile file "import Child\nimplementation ops :: Derived Nat where\n  act x = x + 1\n"
  ancestor "act x"
  check (["check",file] ++ flags) "" ExitSuccess "ok\n" ["modules 3 inferred, 1 reused"]
  ancestor "x"
  check (["check",file] ++ flags) "" failed "" ["(99)","cannot prove law"]

entryStore :: FilePath -> IO ()
entryStore dir = do
  let file = dir </> "Incremental.tel"
      helper = dir </> "Counts.tel"
      args cmd = [cmd,file,"--store",dir </> "cache"]
      objects = do
        let root = dir </> "cache" </> "objects"
        shards <- listDirectory root
        let paths shard = map ((root </> shard) </>) <$> listDirectory (root </> shard)
        sort . concat <$> mapM paths shards
      build = check (args "build") "" ExitSuccess
                (unlines [dir </> "Incremental.step",dir </> "Incremental.cost"])
      reused = "specializations 0 built, 1 reused"
      lowered = "native bodies 0 lowered, 4 reused"
      stream = args "stream" ++ ["--jobs","2"]
      compile options messages = do
        (status,_,err) <- readProcessWithExitCode "telomare" (args "compile" ++ options) ""
        unless (status == ExitSuccess && all (`isInfixOf` err) messages)
          (fail (show (status,err)))
      forecast path = do
        result@(status,_,_) <- readProcessWithExitCode path ["--jobs","2"] "3\n"
        unless (status == ExitSuccess) (fail (show result))
        pure result
  copyFile "examples/surface/Incremental.tel" file
  copyFile "examples/surface/Counts.tel" helper
  check (args "check") "" ExitSuccess "ok\n" ["check [miss]"]
  build ["build [miss]","modules 0 inferred, 3 reused","module proofs 0 verified, 2 reused",reused,"native bodies 4 lowered, 0 reused"]
  build ["build [cached]"]
  -- Different bundle modes can use the same individual machine routines.
  compile [] ["compile [miss]",reused,lowered,"native routines 0 emitted, 2 reused"]
  compile ["--emit","native-cost"] ["compile [miss]",lowered,"native routines 0 emitted,"]
  paired <- forecast (dir </> "Incremental.cost")
  single <- forecast (dir </> "Incremental.native-cost")
  unless (paired == single) (fail (show (paired,single)))
  check stream "3\n" ExitSuccess "(3, 6)\n" ["stream [cached]"]
  before <- objects
  -- At eight units per source character either edit used to cross a
  -- 65,536-unit proof budget boundary. Neither adds a reachable token.
  let unused = dir </> "Unused.tel"
      padding = replicate 8192 'x'
      proofs = "proofs 0 checked, 1 reused"
  writeFile unused ("unused = \"" ++ padding ++ "\"\n")
  build ["build [miss]",reused,proofs,lowered,"native routines 0 emitted,"]
  removeFile unused
  -- An unused function in the entry adds over 1,024 decoded characters
  -- without changing any of the three proofs or their specializations.
  appendFile file ("ignored x = \"" ++ take 1100 padding ++ "\"\n")
  build ["build [miss]","specializations 0 built, 3 reused","proofs 0 checked, 3 reused",lowered,"native routines 0 emitted,"]
  copyFile "examples/surface/Incremental.tel" file
  appendFile file ("-- " ++ padding ++ "\n")
  check stream "3\n" ExitSuccess "(3, 6)\n" ["stream [miss]",reused,proofs,lowered,"native routines 0 emitted, 2 reused"]
  after <- objects
  unless (before == after && not (null after)) (fail "duplicate reply after an unrelated edit")
  -- A damaged reply must be rebuilt and repaired for both source keys.
  forM_ after (\path -> writeFile path "damaged")
  check stream "3\n" ExitSuccess "(3, 6)\n" ["stream [miss]","native routines 0 emitted, 2 reused"]
  copyFile "examples/surface/Incremental.tel" file
  check stream "3\n" ExitSuccess "(3, 6)\n" ["stream [cached]"]
  writeFile helper "export (tally)\ntally [] = 0\ntally (_:xs) = 2 + tally xs\n"
  check stream "3\n" ExitSuccess "(5, 6)\n"
    ["modules 1 inferred, 2 reused","specializations 2 built, 1 reused",
     "native bodies 1 lowered, 3 reused","native routines 1 emitted, 1 reused"]
  -- An unchanged entry must still wait for independent obligations.
  appendFile file "law invalid = False\n"
  check stream "3\n" (ExitFailure 1) "" ["cannot prove law"]
  -- A new constant leaves the other member's resume labels alone.
  -- A non-tail call allocates a new label in their shared frame.
  let mutual base suffix output counts = do
        writeFile file (unlines
          ["f 0 = " ++ base, "f n = g (n-1)" ++ suffix, "g 0 = 3", "g n = f (n-1)"
          ,"step ((_,n),_) = (0,(f n,g n))"])
        check stream "5\n" ExitSuccess (output ++ "\n") [counts]
  mutual "1" "" "(3, 1)" "native bodies 3 lowered, 2 reused"
  mutual "2" "" "(3, 2)" "native bodies 1 lowered, 4 reused"
  mutual "2" " + 1" "(6, 4)" "native bodies 2 lowered, 3 reused"

proofStore :: FilePath -> IO ()
proofStore dir = do
  let file = dir </> "Incremental.tel"
      helper = dir </> "Counts.tel"
      store = ["--store",dir </> "proofs"]
      cached args@["stream",path] input status output messages = do
        check (["check",path] ++ store) "" status (if status == ExitSuccess then "ok\n" else "") messages
        when (status == ExitSuccess) (check args input status output [])
      cached _ _ _ _ _ = fail "expected a source stream"
      verify = ["check",file] ++ store
      run = ["stream",file]
      hits = ["check [cached]"]
      misses = ["check [miss]"]
      restore = copyFile "examples/surface/Counts.tel" helper
  original <- readFile' "examples/surface/Incremental.tel"
  writeFile file original
  restore
  check verify "" ExitSuccess "ok\n" misses
  check verify "" ExitSuccess "ok\n" hits
  let expressions = ["stream","examples/surface/Expressions.tel"]
  forM_ ["[miss]","[cached]"] $ \status ->
    cached expressions "[2,3,4]\n" ExitSuccess "9\n" ["check " ++ status]
  let trees = dir </> "LayeredTree.tel"
      client = dir </> "TreeFolds.tel"
      runTrees = ["stream",client]
  copyFile "examples/surface/LayeredTree.tel" trees
  copyFile "examples/surface/TreeFolds.tel" client
  forM_ ["[miss]","[cached]"] $ \status ->
    cached runTrees "[1,2,3]\n" ExitSuccess "(6, 6)\n" ["check " ++ status]
  appendFile trees "\nexport (Tree, Leaf, Node, Tree.Layer, Tree.Layer.Leaf, Tree.Layer.Node, Tree.Layer.functor)\n"
  cached runTrees "0\n" (ExitFailure 1) "" ["Tree.recursive"]
  -- A helper can change the proof without changing the methods' types.
  let mirror = dir </> "Mirror.tel"
      checkMirror = ["check",mirror] ++ store
  pairSource <- readFile' "test/cases/ok_layer_iso.tel"
  writeFile mirror pairSource
  check checkMirror "" ExitSuccess "ok\n" misses
  check checkMirror "" ExitSuccess "ok\n" hits
  writeFile mirror (unlines [if line == "into (Tree.Layer.Node l r) = Node r l"
                             then "into (Tree.Layer.Node l r) = Node l r" else line
                            | line <- lines pairSource])
  check checkMirror "" (ExitFailure 1) "" ["(99) cannot prove law"]
  -- Locations and spellings belong to the invocation, even across modules.
  writeFile file ("-- new positions\n" ++ original)
  check verify "" ExitSuccess "ok\n" misses
  writeFile helper "export (countItems)\n\ncountItems [] = 0\ncountItems (_:rest) = 1 + countItems rest\n"
  writeFile file (unlines [if line == "nextIndex xs = tally xs + 1"
                           then "nextIndex items = countItems items + 1" else line
                          | line <- lines original])
  check verify "" ExitSuccess "ok\n" misses
  let moved = dir </> "App.tel"
  copyFile file moved
  check (["check",moved] ++ store) "" ExitSuccess "ok\n" misses
  -- An unused function changes the fresh supply but has no runtime role.
  appendFile file "extra f x = f (f x)\n"
  check verify "" ExitSuccess "ok\n" misses
  restore
  writeFile file original
  cached run "3\n" ExitSuccess "(3, 6)\n" misses
  writeFile helper "export (tally)\ntally [] = 0\ntally (_:xs) = 2 + tally xs\n"
  check verify "" ExitSuccess "ok\n" misses
  cached run "3\n" ExitSuccess "(5, 6)\n" hits
  -- The client depends on the imported type even if its own source and
  -- the provider's allocation of inference variables stay the same.
  let constant x = writeFile helper ("export (tally)\ntally [] = " ++ x ++ "\ntally (_:xs) = tally xs\n")
  constant "0"
  check verify "" ExitSuccess "ok\n" misses
  constant "False"
  check verify "" (ExitFailure 1) "" ["(60) type mismatch"]
  restore
  check verify "" ExitSuccess "ok\n" hits
  -- The erased program is unchanged by this annotation. A cached success
  -- must never mask a new obligation, even after a source position change.
  let invalid = unlines [if line == "double x = x + x"
                         then "double x = assert (\\_ -> False) (x + x)" else line
                        | line <- lines original]
  writeFile file invalid
  check verify "" (ExitFailure 1) "" [":8:12 (96)"]
  writeFile file ("\n" ++ invalid)
  check verify "" (ExitFailure 1) "" [":9:12 (96)"]
  -- Failed checks never publish a successful bundle.
  writeFile file "first n ensures \\r -> False\nfirst n = n\n"
  check verify "" (ExitFailure 1) "" ["(98)"]
  writeFile file "\nrenamed x ensures \\y -> False\nrenamed x = x\n"
  check verify "" (ExitFailure 1) "" ["(98)"]
  writeFile file original
  check verify "" ExitSuccess "ok\n" hits
  let scope = dir </> "Scope.tel"
      scoped = ["stream",scope]
  writeFile scope "step (_, (s, i)) = (s, (\\x -> x) i)\n"
  cached scoped "3\n" ExitSuccess "3\n" misses
  writeFile scope "\nstep (_, (seed, raw)) = (seed, (\\seed -> seed) raw)\n"
  forM_ ["[miss]","[cached]"] $ \status ->
    cached scoped "3\n" ExitSuccess "3\n"
      ["check " ++ status,scope ++ ":2:34: warning: seed shadows an existing name"]
  writeFile scope "step (_, (seed, raw)) = (seed, (\\v -> seed) raw)\n"
  cached scoped "3\n" ExitSuccess "0\n" misses
  writeFile scope "step (_, (seed, seed)) = (seed, (\\v -> v) seed)\n"
  cached scoped "3\n" (ExitFailure 1) "" ["duplicate variable in pattern"]
  -- Both the constructors and the patterns erase to pairs. Coverage
  -- evidence for a product must not leak into a tree specialization.
  let pairs pat make = "step (_,(_,i)) = (0,map (\\" ++ pat ++ " -> x) (map (\\y -> " ++ make ++ ") (forest i)))\n"
  writeFile scope (pairs "(x,_)" "(y,y)")
  forM_ ["[miss]","[cached]"] $ \status ->
    cached scoped "[2,3]\n" ExitSuccess "[2, 3]\n" ["check " ++ status]
  writeFile scope (pairs "(PackFix (x:_))" "treeCons y y")
  cached scoped "[0]\n" (ExitFailure 1) "" ["(92)"]
  -- Reuse the typed match and its specialization with a pending argument.
  copyFile "examples/surface/History.tel" scope
  forM_ ["[miss]","[cached]"] $ \status ->
    cached scoped "[5]\n[3,1,4]\n" ExitSuccess "1\n(5, 1)\n" ["check " ++ status]
  -- The TotalOrder argument needs a generated adapter for le. Give the
  -- adapter a different fresh ID and rename both type and term variables.
  let adapters = dir </> "Adapters.tel"
      adapt = ["stream",adapters]
      program a parameter = unlines
        ["import OrderInstances","pick :: TotalOrder " ++ a ++ " -> " ++ a ++ " -> " ++ a ++ " -> " ++ a,
         "pick " ++ parameter ++ " x y = if le " ++ parameter ++ " x y then x else y",
         "step (_, (s,i)) = (s, pick ascending (readNat 0 i) 2)"]
  writeFile adapters (program "a" "order")
  cached adapt "3\n" ExitSuccess "2\n" misses
  writeFile adapters (program "item" "ordering" ++ "longer f x = f (f (f x))\n")
  cached adapt "3\n" ExitSuccess "2\n" misses
  -- A mutually recursive component must be checked and recovered as a unit.
  let mutual = dir </> "Mutual.tel"
      verifyMutual = ["check",mutual] ++ store
  copyFile "test/cases/ok_mutual.tel" mutual
  check verifyMutual "" ExitSuccess "ok\n" misses
  check verifyMutual "" ExitSuccess "ok\n" hits
  src <- readFile' mutual
  writeFile mutual (unlines [if line == "odd (PackFix []) = 0" then "odd (PackFix []) = 2" else line
                            | line <- lines src])
  check verifyMutual "" ExitSuccess "ok\n" misses
  cached ["stream",mutual] "1\n" ExitSuccess "2\n" hits
  let retry = dir </> "Retry.tel"
      runRetry = ["stream",retry]
  copyFile "test/cases/ok_match_retry.tel" retry
  forM_ ["[miss]","[cached]"] $ \status ->
    cached runRetry "(2, 1)\n" ExitSuccess "(2, 3)\n" ["check " ++ status]
  copyFile "test/cases/bad_match_parent.tel" retry
  cached runRetry "" (ExitFailure 1) "" ["(90)"]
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
      result <- timeout 60000000 $ do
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
  -- The paired folds share one visit per link and pay three fixed debits.
  compareTime "Spines"
    [ "total a [] = a", "total a (x:xs) = total (extendTree a x) xs"
    , "step (_, (s,i)) = let xs = forest i in (s,(length xs,total emptyTree xs))" ] "1"
  cheap "Spines" "1" "8" "11"
  cheap "Spines" "1" "[7]" "4"
  cheap "Spines" "1" "[1,2,2]" "6"
  -- The count reads the state size directly. One call in walk is a tail transfer.
  -- Read both size fields after the previous input becomes state.
  compareTime "Folds"
    [ "count (PackFix []) = 0"
    , "count (PackFix (x:xs)) = 1 + count x + count (PackFix xs)"
    , "walk (PackFix []) a = a"
    , "walk (PackFix (x:xs)) a = walk x (walk (PackFix xs) (a+1))"
    , "step (_, (s,i)) = (i,count s + walk i 0)" ] "1"
  cheap "Folds" "1" "1000000000000" "3000000000003"
  -- Same node count, different height. A numeral anywhere in a
  -- tree must be measured without expanding its chain of pairs.
  writeFile "Tree.tel" (unlines
    [ "count (PackFix []) = 0", "count (PackFix (x:xs)) = 1 + count x + count (PackFix xs)"
    , "step ((_,n),(s,i)) = (s,count (if n == 2 then firstTree i else if n == 0 then s else i))" ])
  compile ["compile","Tree.tel","--emit","native-span"]
  let balanced = iterate (\x -> "(" ++ x ++ "," ++ x ++ ")") "0" !! 10
      checkSpan name limit inputs expected = do
        result <- readProcessWithExitCode ("./" ++ name ++ ".native-span")
          ["--state","42","--jobs","4","--instructions",limit] (unlines inputs)
        unless (result == (ExitSuccess,unlines expected,"")) (fail (show (name,result)))
  checkSpan "Tree" "3000" [balanced,"1023"]
    ["(4095, 23, 1023, 10, 16383, 19, 515, 1)","(4095, 2049, 1023, 1023, 16383, 3, 4, 1)"]
  checkSpan "Tree" "500" ["1000000000000","(1,1000000000000)"]
    [ "(4000000000003, 2000000000003, 1000000000000, 1000000000000, 8191000008192, 3, 4, 1)"
    , "(4000000000011, 2000000000005, 1000000000002, 1000000000001, 8191000008192, 5, 5, 1)" ]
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
      lengths name source stack ticks = do
        compileSpine name source
        let inputs = ["0","8","[7]","[1,2,2]","1000000000000","(1,1000000000000)"]
            rows = zip3 ticks ["4","4","5","7","4","5"] (repeat "1")
        forecast name "300" "42" "1" inputs
          ["(" ++ intercalate ", " [t,k,r,f] ++ ")" | ((t,r,f),k) <- zip rows ("0":repeat stack)]
        checkSpan name "300" inputs
          ["(" ++ intercalate ", " [t,t,"0","0",f,k,r,f] ++ ")" | ((t,r,f),k) <- zip rows ("0":repeat stack)]
  lengths "Length" ["step (_, (s,i)) = (s,length (forest i))"] "0"
    ["3","11","4","6","1000000000003","1000000000004"]
  lengths "TailLength" ["go [] n = n","go (_:xs) n = go xs (n+1)",
                        "step (_, (s,i)) = (s,go (forest i) 0)"] "0"
    ["3","11","4","6","1000000000003","1000000000004"]
  -- An ordinary prefix adds one iteration. The tail
  -- projection shares the wide suffix, so it adds no decrement charge.
  let wideLists = ["9223372036854775811","(1,9223372036854775811)"]
  forecast "Length" "40" "42" "1" wideLists
    ["(9223372036854775814, 0, 10, 8)","(9223372036854775815, 0, 11, 9)"]
  checkSpan "Length" "300" wideLists
    ["(9223372036854775814, 9223372036854775814, 0, 0, 8, 0, 13, 8)",
     "(9223372036854775815, 9223372036854775815, 0, 0, 9, 0, 15, 9)"]
  checkSpan "TailLength" "300" wideLists
    ["(9223372036854775814, 9223372036854775814, 0, 0, 8, 0, 13, 8)",
     "(9223372036854775815, 9223372036854775815, 0, 0, 9, 0, 15, 9)"]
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
    ["(1000000000003, 0, 4, 1)","(1000000000004, 0, 5, 1)","(7, 0, 11, 4)",
     "(1000000000004, 0, 9, 1000000000002)","(9223372036854775814, 0, 8, 4)"]
  checkSpan "SumList" "300" sums
    ["(1000000000003, 1000000000003, 0, 0, 1, 0, 4, 1)",
     "(1000000000004, 1000000000004, 0, 0, 1, 0, 5, 1)",
     "(7, 7, 0, 0, 4, 0, 12, 4)",
     "(1000000000004, 1000000000004, 0, 0, 1000000000002, 0, 1000000000008, 1000000000002)",
     "(9223372036854775814, 9223372036854775814, 0, 0, 4, 0, 9, 4)"]
  let ones = "[" ++ concat (replicate 999 "1,") ++ "1]"
  forecast "SumList" "3500" "42" "4" [ones] ["(1003, 0, 1004, 1)"]
  checkSpan "SumList" "3500" [ones] ["(1003, 1003, 0, 0, 1, 0, 1004, 1)"]
  -- With the cursor second, retain the exact sum for the next record.
  compareTime "SavedSum" (spinLoop ++
    ["total a [] = a","total a (x:xs) = total (extendTree a x) xs",
     "step ((s,_),(_,i)) = (total emptyTree (forest i),spin s 0)"]) "12"
  cheap "SavedSum" "12" "(7,1000000000000)\n[[1,2,3],7]\n0" "1000000000006\n14\n15"
  -- A right fold saves only the head. A run of zero heads takes one
  -- stack word, above two for each nonzero head.
  compileSpine "RightSum" ["total [] = emptyTree","total (x:xs) = extendTree (total xs) x",
                           "step (_, (s,i)) = (s,total (forest i))"]
  let runs = ["1000000000000","(7,1000000000000)","4611686018427387904"]
  forecast "RightSum" "40" "42" "1" runs
    ["(2000000000003, 1, 4, 1)","(2000000000005, 3, 5, 1)",
     "(9223372036854775811, 1, 4, 1)"]
  checkSpan "RightSum" "300" runs
    ["(2000000000003, 2000000000003, 0, 0, 1, 1, 4, 1)",
     "(2000000000005, 2000000000005, 0, 0, 1, 3, 5, 1)",
     "(9223372036854775811, 9223372036854775811, 0, 0, 1, 1, 4, 1)"]
  -- One word counts even a run whose length needs a limb.
  forecast "RightSum" "40" "42" "1" wideLists
    ["(18446744073709551625, 1, 8, 4)",
     "(18446744073709551627, 3, 9, 4)"]
  let foldSum = "foldr (flip extendTree) emptyTree (forest i)"
  compileSpine "FoldSum" ["step (_, (s,i)) = (s," ++ foldSum ++ ")"]
  forecast "FoldSum" "40" "42" "1" runs
    ["(2000000000003, 1, 4, 1)","(2000000000005, 3, 5, 1)",
     "(9223372036854775811, 1, 4, 1)"]
  checkSpan "FoldSum" "300" runs
    ["(2000000000003, 2000000000003, 0, 0, 1, 1, 4, 1)",
     "(2000000000005, 2000000000005, 0, 0, 1, 3, 5, 1)",
     "(9223372036854775811, 9223372036854775811, 0, 0, 1, 1, 4, 1)"]
  compareTime "SavedFold" (spinLoop ++ ["step ((s,_),(_,i)) = (" ++ foldSum ++ ",spin s 0)"]) "16"
  cheap "SavedFold" "16" "(7,1000000000000)\n[[1,2,3],7]\n0" "2000000000007\n16\n15"
  -- Either argument can be the counter. Arguments travel in slots, so the
  -- rank does not change the reserve.
  compile ["compile","Count.tel","--emit","native-cost"]
  forecast "Count" "32" "42" "1" ["0","1000","1000000000000"]
    ["(3, 0, 4, 1)","(1003, 0, 4, 1)","(1000000000003, 0, 4, 1)"]
  forecast "Count" "32" "0" "4" ["0","1000000000000"]
    ["[3, 0, 1]","[1000000000003, 0, 1]"]
  forecast "Count" "500" "9223372036854775808" "1" ["1"] ["(4, 0, 10, 5)"]
  -- The first call supplies a predicate and one arm's output. Only
  -- the call inside the other arm may skip the actual recurrence.
  writeFile "Modular.tel" (unlines
    [ "go 0 x = x", "go k x = go (k-1) ((x * x + k) % 11)"
    , "step ((s,n),_) = let r = go 1 s in (s,if r == 5 then go n r else r)" ])
  compile ["compile","Modular.tel","--emit","native-cost"]
  forecast "Modular" "100" "2" "1" ["1000000000000"] ["(1000000000006, 0, 4, 1)"]
  forecast "Modular" "100" "0" "1" ["1"] ["[4, 0, 1]"]
  checkCost "42" "1" ["0","1","2","[7]","12","24","100"]
    ["(3, 0, 4, 1)","(3, 0, 4, 1)","(7, 2, 4, 1)","(3, 0, 5, 1)","(931, 22, 4, 1)",
     "(300099, 46, 4, 1)","(2292591376055268336403, 198, 208, 1146295688027634168201)"]
  checkCost "0" "1" ["0","24"] ["[3, 0, 1]","[300099, 46, 1]"]
  checkCost "42" "4" ["24"] ["(300099, 46, 4, 1)"]
  -- The map loop and its outlined element routine both use the ordinary
  -- recurrence. Each Fibonacci call releases its stack between lanes.
  fibStep "MapFib" "(s,map f [n,n+1,n+2,n+3])" "128"
  compile ["compile","MapFib.tel","--emit","native-cost"]
  forecast "MapFib" "900" "42" "1" ["0","18","24"]
    ["(35, 9, 12, 9)","(158419, 46, 12, 9)","(2842595, 58, 12, 9)"]
  forecast "MapFib" "900" "42" "4" ["24"] ["(2842595, 58, 12, 9)"]
  -- Each lane contributes its own span and depth inside the map forks.
  -- Even the largest forecast must fit without expanding those call trees.
  compile ["compile","MapFib.tel","--emit","native-span"]
  parallel <- readProcessWithExitCode "./MapFib.native-span"
    ["--state","42","--jobs","4","--instructions","2100"] "0\n18\n24\n"
  let reports = unlines
        [ "(35, 16, 7, 6, 9, 9, 12, 9)"
        , "(158419, 52, 39603, 24, 327649, 46, 12, 9)"
        , "(2842595, 64, 710647, 30, 5823810, 58, 12, 9)" ]
  unless (parallel == (ExitSuccess,reports,"")) (fail (show parallel))
  mapped <- readProcessWithExitCode "./MapFib"
    ["--state","42","--jobs","1","--instructions","2842595","--cells","12","--stack","58"] "24\n"
  unless (mapped == (ExitSuccess,"[46368, 75025, 121393, 196418]\n","")) (fail (show mapped))
  -- Eight lanes run side by side. A larger countdown changes each lane's
  -- serial work, leaving the fork schedule and immediate allocation fixed.
  compareTime "MapCalls" (spinLoop ++
    ["step (_, (s,i)) = (s,map (spin (readNat 0 i)) [1,2,3,4,5,6,7,8])"]) "2"
  compile ["compile","MapCalls.tel","--emit","native-cost"]
  compile ["compile","MapCalls.tel","--emit","native-span"]
  let counts = ["0","1000","1000000000000"]
  forecast "MapCalls" "4000" "42" "4" counts
    ["(43, 24, 20, 17)","(8043, 24, 20, 17)","(8000000000043, 24, 20, 17)"]
  lanes <- readProcessWithExitCode "./MapCalls.native-span"
    ["--state","42","--jobs","4","--instructions","4000"] (unlines counts)
  let laneReports = unlines
        [ "(43, 20, 8, 8, 17, 24, 20, 17)"
        , "(8043, 1020, 8, 8, 24590, 24, 20, 17)"
        , "(8000000000043, 1000000000020, 8, 8, 73736, 24, 20, 17)" ]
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
    ["(1000000000003, 0, 4, 1)","(5000000000008, 0, 4, 1)"]
  forM_ [("42","4"),("0","1")] $ \(state,cells) -> do
    result <- readProcessWithExitCode "./Two"
      ["--state",state,"--jobs","1","--cells",cells,"--stack","46","--instructions","300099"] "24\n"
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
  forM_ [("Wrapped",("34","4"),"2585","(16723, 34, 4, 1)"),
         ("Shared",("34","5"),"(2584, 2584)","(16723, 34, 5, 2)"),
         ("Both",("36","4"),"6765","(43781, 36, 4, 1)")] $ \(name,(stack,cells),value,report) -> do
    compile ["compile",name ++ ".tel","--emit","native-cost"]
    forecast name "80" "42" "1" ["18"] [report]
    result <- readProcessWithExitCode ("./" ++ name)
      ["--state","42","--jobs","1","--cells",cells,"--stack",stack] "18\n"
    unless (result == (ExitSuccess,value ++ "\n","")) (fail (show (name,result)))
  forecast "Both" "80" "42" "4" ["18"] ["(43781, 36, 4, 1)"]
  -- Inside a loop the two calls have the same invariant price.
  -- Evaluate it once, count it twice, and skip it for zero iterations.
  compareTime "Batches" (fib ++
    [ "go 0 x = x", "go k x = go (k-1) (x + f 18 + f 18)"
    , "step (_, (s,i)) = (s,go (readNat 0 i) 0)" ]) "21"
  cheap "Batches" "2" "0" "3"
  cheap "Batches" "21" "1000000000000" "33445000000000003"
  compile ["compile","Batches.tel","--emit","native-cost"]
  forecast "Batches" "30" "42" "1" ["0"] ["(3, 0, 4, 1)"]
  forecast "Batches" "60" "42" "1" ["1","48","1000000000000"]
    ["(33448, 34, 4, 1)","(1605363, 34, 4, 1)","(33445000000000003, 34, 4, 1)"]
  forecast "Batches" "60" "42" "4" ["48"] ["(1605363, 34, 4, 1)"]
  -- Repeating a closed pair adds to span and keeps its nesting depth.
  compile ["compile","Batches.tel","--emit","native-span"]
  repeated <- readProcessWithExitCode "./Batches.native-span"
    ["--state","42","--jobs","4","--instructions","1000"] "0\n1\n48\n1000000000000\n"
  let batches = unlines
        [ "(3, 3, 0, 0, 1, 0, 4, 1)"
        , "(33448, 40, 8361, 18, 73720, 34, 4, 1)"
        , "(1605363, 1779, 401328, 18, 3292783, 34, 4, 1)"
        , "(33445000000000003, 37000000000003, 8361000000000000, 18, 68486998750008192, 34, 4, 1)" ]
  unless (repeated == (ExitSuccess,batches,"")) (fail (show repeated))
  batch <- readProcessWithExitCode "./Batches"
    ["--state","42","--jobs","1","--cells","4","--stack","34","--instructions","1605363"] "48\n"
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
  cheap "UniformMap" "2" "1000000000000" "8000000000043"
  compareTime "Widths"
    ["step (_, (s,i)) = (s,map (\\x -> length (forest x)) (forest i))"] "24"
  cheap "Widths" "13" "[5,2,1,2,3,4,3,2,9]" "79"
  -- The first call supplies a real value, the second only its cost.
  -- Both kinds of call target the same recursive component.
  fibStep "Branch" "(s,if f (n%5) == 1 then f n else 1 + f (n+1))" "2000"
  -- The predicate is a call. Charge it once, then only the chosen
  -- arm. The worker count changes the reserve, not the path.
  compile ["compile","Branch.tel","--emit","native-cost"]
  forecast "Branch" "80" "42" "1" ["1","18","24"]
    ["(5, 0, 4, 1)","(27069, 36, 4, 1)","(485589, 48, 4, 1)"]
  forecast "Branch" "80" "42" "4" ["18"] ["(27069, 36, 4, 1)"]
  let branchCost name body = do
        let file = name ++ ".tel"
        writeFile file (unlines (fib ++ spinLoop ++
          ["step (_, (s,i)) = let n = readNat 0 i in " ++ body]))
        compile ["compile",file,"--emit","native-cost"]
  branchCost "Guarded" "(s,if n < 2 then 0 else f n)"
  forecast "Guarded" "48" "42" "1" ["0","18","24"]
    ["(1, 0, 4, 1)","(16723, 34, 4, 1)","(300099, 46, 4, 1)"]
  branchCost "Skipped" "(s,if n < 2 then f 24 else spin 1000000 n)"
  forecast "Skipped" "48" "42" "1" ["0"] ["(300099, 46, 4, 1)"]
  branchCost "Selected" "let a = if n < 2 then 1 else if n < 6 then f n else f (n-1) in (s,f a + a)"
  forecast "Selected" "60" "42" "1" ["0","4","7"]
    ["(3, 0, 4, 1)","(29, 6, 4, 1)","(185, 14, 4, 1)"]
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

-- The external compiler owns the check. An invalid source distinguishes
-- its answer from a silent fallback to the embedded compiler.
compilerTests :: FilePath -> IO ()
compilerTests dir = do
  let source = dir </> "Invalid.tel"
      exe = dir </> "compiler"
      script commands = do
        writeFile exe ("#!/bin/sh\nread -r request\n" ++ commands ++ "\n")
        perms <- getPermissions exe
        setPermissions exe perms {executable=True}
      selected = ["check",source,"--compiler",exe]
      bad args msg = check args "" (ExitFailure 1) "" [msg]
  writeFile source "law broken = False\n"
  -- The reply (0,[]) is a success without warnings.
  script "echo 1"
  check selected "" ExitSuccess "ok\n" []
  script "echo 1; echo 1"
  bad selected "expected one compiler reply"
  script "echo 0"
  bad selected "empty compiler reply"
  script "echo invalid"
  bad selected "invalid compiler reply"
  script "echo 1; echo failed >&2; exit 7"
  check selected "" (ExitFailure 1) "" ["status 7","failed"]
  renameFile exe (exe ++ ".core")
  bad ["check",source,"--compiler",exe ++ ".core"] "requires a native executable"
  bad ["check",source,"--compiler-cells","1"] "requires --compiler"
  bad ["build","old.core"] "expected a .tel"
  forM_ ["--backend","--model","--seed","--proof-opt","--checked"] $ \flag ->
    bad ["stream",source,flag] ("unknown option " ++ flag)

-- One program for each way the CLI can answer. build-test covers the
-- language itself.
sourceTests :: FilePath -> IO ()
sourceTests dir = do
  let file = dir </> "Client.tel"
      library = dir </> "Shared.tel"
      failed = ExitFailure 1
  writeFile library "export (scale)\nscale :: Nat -> Nat\nscale n requires n > 1\nscale n = n * 3\n"
  check ["check",library] "" ExitSuccess "ok\n" []
  writeFile file "import Shared\nstep ((s,n),_) = (s+1,if n > 1 then scale n + s else n)\n"
  check ["check",file] "" ExitSuccess "ok\n" []
  check ["stream",file] "0\n4\n5\n" ExitSuccess "0\n13\n17\n" []
  -- Name the module, position and diagnostic for each kind of rejection.
  -- An unproved precondition points at the callee's definition, so leave
  -- its position open here.
  forM_ [ ("step ((s,n),_) = (s,scale n","3:1","(9)")
        , ("step ((s,n),_) = (s,missing n)","2:21","(14)")
        , ("step ((s,n),_) = (s,n + True)","2:25","(60)")
        , ("step ((s,n),_) = (s,scale n)","","(97)") ] $ \(body,position,tag) -> do
    writeFile file ("import Shared\n" ++ body ++ "\n")
    forM_ ["check","stream"] $ \command ->
      check [command,file] "0\n" failed "" ["Client:" ++ position,tag]
  -- An editor can leave a dangling lock link. Neither that nor another
  -- unusable sibling may stop a program that never imports it.
  let source = "import Shared\nstep ((s,n),_) = (s,if n > 1 then scale n else n)\n"
      broken = dir </> "Latin.tel"
  writeFile file source
  createFileLink "nobody@nowhere.1" (dir </> ".#Client.tel")
  createDirectory (dir </> "Folder.tel")
  check ["check",file] "" ExitSuccess "ok\n" []
  withBinaryFile broken WriteMode (`hPutStr` "x = \233\n")
  check ["check",file] "" ExitSuccess "ok\n" ["ignoring " ++ broken]
  writeFile file ("import Latin\n" ++ source)
  check ["check",file] "" failed "" ["ignoring " ++ broken,"Client:1:1","(54)"]
  removeFile broken
  -- The output cannot replace a source.
  writeFile file source
  check ["compile",file,"-o",file] "" failed "" ["refusing to write"]
  unchanged <- readFile file
  unless (unchanged == source) (fail "compile replaced its source")
  -- A sibling with the name of a shipped module leaves the library alone.
  writeFile (dir </> "Map.tel") "foo x = x + 1\n"
  writeFile file "import Set\nimport Map\nstep ((s,n),_) = (s,foo n)\n"
  check ["check",file] "" ExitSuccess "ok\n" []
  writeFile (dir </> "Map.tel") "foo x = x + True\n"
  check ["check",file] "" failed "" ["./Map:1:","(60)"]

nativeTests :: FilePath -> IO ()
nativeTests dir = do
  let success args = do
        (status,_,err) <- readProcessWithExitCode "telomare" args ""
        unless (status == ExitSuccess) (fail (show (args,err)))
      source = "examples/surface/CheckedCounter.tel"
      stream = ["stream",source]
      step = dir </> "CheckedCounter.step"
      cost = dir </> "CheckedCounter.cost"
      expect file args input expected = do
        actual <- readProcessWithExitCode file args input
        unless (actual == (ExitSuccess,expected,"")) (fail (show (file,actual)))
  streaming stream
  fatalOpenPipe stream
  check (stream ++ ["--jobs","2","--state","2"]) "1\n4\n" ExitSuccess "3\n7\n" []
  check (stream ++ ["--output-bytes","1"]) "1\n23\n1\n" (ExitFailure 1) "1\n2\n" ["line 2 (OutputLimit)"]
  check ["build",source,"-o",dir] "" ExitSuccess (unlines [step,cost]) []
  expect step ["--state","2"] "1\n" "3\n"
  -- Report output that could not be written.
  withFile "/dev/full" WriteMode $ \full -> do
    let command = (proc step []) {std_in=CreatePipe,std_out=UseHandle full,std_err=CreatePipe}
    withCreateProcess command $ \input _ err process -> case (input,err) of
      (Just hin,Just herr) -> do
        hPutStr hin "1\n" >> hClose hin
        message <- hGetContents herr
        unless ("cannot write output" `isInfixOf` message) (fail ("full disk: " ++ message))
        status <- waitForProcess process
        unless (status == ExitFailure 1) (fail ("full disk: " ++ show status))
      _ -> fail "missing pipes"
  expect cost ["--state","2"] "1\n" "(1, 0, 4, 1)\n"
  withCurrentDirectory dir $ do
    writeFile "Identity.tel" "step (_, (s,i)) = (s,i)\n"
    success ["compile","Identity.tel","--emit","native-cost"]
    expect "./Identity.native-cost" [] "0\n3\n" "[1, 0, 1]\n[1, 0, 1]\n"
    success ["compile","Identity.tel","--emit","native-span"]
    expect "./Identity.native-span" ["--jobs","2"] "0\n3\n" "[1, 1, 0, 0, 0, 0, 1]\n[1, 1, 0, 0, 0, 0, 1]\n"
    nativeTimeTests success

main :: IO ()
main = do
  -- Cabal can put the executable on PATH as a relative directory, which
  -- stops working once a check changes to its scratch directory.
  path <- getSearchPath >>= mapM makeAbsolute
  setEnv "PATH" (intercalate [searchPathSeparator] path)
  -- Without a native compiler, say so explicitly to avoid the hint.
  selected <- lookupEnv "TELOMARE_COMPILER"
  when (selected == Nothing) (setEnv "TELOMARE_COMPILER" "embedded")
  args <- getArgs
  case args of
    ["--content-store"] -> storeTests
    ["--native"] -> withScratch nativeTests
    ["--prelude-examples"] -> preludeExamples
    [] -> allTests
    _ -> fail "expected --content-store, --native, --prelude-examples or no arguments"

preludeExamples :: IO ()
preludeExamples =
  forM_ ["Collections","Examples","FunctionalChecks","Generic"] $ \name -> do
    let file = "test/prelude" </> name ++ ".tel"
    (code,out,err) <- readProcessWithExitCode "telomare" ["test",file,"--no-cache"] ""
    unless (code == ExitSuccess) (fail (file ++ "\n" ++ out ++ err))

-- Only the embedded compiler splits a request into units, so these tests
-- choose it whatever the caller selected.
storeTests :: IO ()
storeTests = withCompiler (Just "embedded") $ do
  withScratch contentStore
  when (arch == "x86_64" && os == "linux") (withScratch entryStore)

withCompiler :: Maybe String -> IO a -> IO a
withCompiler choice action = bracket (lookupEnv name) set (const (set choice >> action))
  where
    name = "TELOMARE_COMPILER"
    set = maybe (unsetEnv name) (setEnv name)

-- An explicit choice wins over the environment, and the environment over an
-- installed build. Suggest installing one only when nothing was chosen.
choiceTests :: FilePath -> IO ()
choiceTests dir = do
  let source = dir </> "Good.tel"
      exe = dir </> "always"
      cache = dir </> "cache"
      args = ["check",source]
      slow = "Run `telomare bootstrap` once"
  writeFile source "x = 1\n"
  writeFile exe "#!/bin/sh\nread -r request\necho failed >&2; exit 7\n"
  getPermissions exe >>= \p -> setPermissions exe p {executable=True}
  withCompiler (Just exe) $ do
    check args "" (ExitFailure 1) "" ["status 7"]
    check (args ++ ["--compiler","embedded"]) "" ExitSuccess "ok\n" []
  withCompiler (Just "embedded") (check args "" ExitSuccess "ok\n" [])
  withCompiler Nothing $ bracket (lookupEnv "XDG_CACHE_HOME") (maybe (unsetEnv "XDG_CACHE_HOME") (setEnv "XDG_CACHE_HOME")) $ \_ -> do
    setEnv "XDG_CACHE_HOME" cache
    check args "" ExitSuccess "ok\n" [slow]

-- Whole replies can be reused with any compiler. The key covers its bytes.
externalStore :: FilePath -> IO ()
externalStore dir = do
  let source = dir </> "Good.tel"
      args = ["check",source,"--store",dir </> "store"]
  writeFile source "x = 1\n"
  check args "" ExitSuccess "ok\n" ["check [miss]"]
  check args "" ExitSuccess "ok\n" ["check [cached]"]
  writeFile source "x = 1 + True\n"
  check args "" (ExitFailure 1) "" ["(60)"]

allTests :: IO ()
allTests = do
  withScratch compilerTests
  withScratch terminalTests
  storeTests
  when (arch == "x86_64" && os == "linux") (withScratch choiceTests)
  withScratch externalStore
  preludeExamples
  when (arch == "x86_64" && os == "linux") $ do
    withScratch proofStore
    withScratch sourceTests
    withScratch nativeTests
