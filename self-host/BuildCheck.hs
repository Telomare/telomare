-- End-to-end checks for the compiler on source bundles.
module Main (main) where

import Control.Monad (forM, forM_, unless, when)
import Data.Char (isLower)
import Data.Either (isLeft)
import Data.List (isInfixOf, isPrefixOf, stripPrefix)
import Numeric.Natural (Natural)
import System.Directory (createDirectory)
import System.Environment (getArgs, getExecutablePath)
import System.FilePath ((</>), (<.>))
import System.IO (hSetBuffering, BufferMode(..), stdout)
import System.Process (callProcess)
import Core.Content (termId)
import Core.Cost (Cost(..), Model(..), measureFresh, measureAllocation, measureTotals)
import Core.Eval (evalWith, inheritedSpace)
import Core.Library (allPrims, primVal)
import Core.Report
import Core.Term (Term)
import Core.Text (printTerm, parseTerm)
import Core.Value
import CoreReply
import SourceBundle
import StepChecks
import TypedParity (typedParity, compareStream)
import Surface.Compile (cStep, compileFile)

type Runner = Val -> IO Val
type Artifacts = (Term,Term)

runner :: Term -> Runner
runner program = doRun
  where
    execute = evalWith True program
    doRun input = do
      let result = execute (boundary zeroV input)
      unless (not (isZero result) && isZero (fstV result)) (fail "bad compiler state")
      pure (sndV result)

tiny :: String -> Val
tiny src = bundle "Root" [("Root",src)] [("Prelude","")]

build :: Runner -> Val -> IO Artifacts
build run input = do
  reply <- run input
  unless (isZero (fstV reply)) (fail (diagnostic reply))
  either fail pure (decodeBuild reply)

reject :: Runner -> Int -> String -> IO ()
reject run tag src = do
  r <- run (tiny src)
  unless (fstV r == N 2 && map (fst . row) (fromListV (sndV r)) == [80,tag])
    (fail ("expected " ++ show tag ++ " for " ++ src ++ ", got " ++ diagnostic r))

-- This backend budgets all fresh allocations. Check both fields for
-- equality so an arbitrary overestimate cannot pass as a good prediction.
checkTotals :: (Val -> Val) -> Val -> (Natural,Natural) -> IO ()
checkTotals predict input (work,allocation) = do
  let space = inheritedSpace input + allocation
  report <- either fail pure (decodeReport Standard (predict input))
  unless (lookupBound "time" report == Just work && lookupBound "space" report == Just space)
    (fail ("expected " ++ show (work,space) ++ ", got " ++ show report))

check :: Artifacts -> [(Val,Val)] -> IO ()
check (code,clock) samples = do
  let predict = evalWith True clock
  forM_ samples $ \(input,want) -> do
    let (actual,Cost work fresh) = measureFresh Digits code input
        allocation = measureAllocation Digits code input
    unless (actual == want) (fail (show (input,want,actual)))
    unless (fresh <= allocation) (fail (show (input,fresh,allocation)))
    checkTotals predict input (work,allocation)

digitsFile :: Term -> String
digitsFile = ("-- newlang-cost 1 digits standard\n" ++) . printTerm "cost"

roundTrip :: Artifacts -> IO Artifacts
roundTrip (code,clock) = do
  parsed <- either fail pure (parseTerm (printTerm "step" code))
  price <- either fail pure (parsePredictor (digitsFile clock))
  let decoded = predictionTerm price
  unless (predictionModel price == Digits && schema price == Standard &&
          termId parsed == termId code && termId decoded == termId clock)
    (fail "artifact serialization changed its identity")
  pure (parsed,decoded)

numbers :: Integer -> Integer -> Val
numbers a b = pairV (N (fromInteger a)) (N (fromInteger b))

factorial, loop :: String
factorial = "step ((n,_),_) = (f n,0); f n decreasing n; f 0 = 1; f n = n * f (n-1)"
loop = "step (_, (s,i)) = (s,loop i); loop x = loop x"

smoke :: Runner -> Int -> IO ()
smoke run tag = do
  artifacts <- build run (tiny factorial)
  check artifacts [(boundary (N n) zeroV,pairV (N (product [1..n])) zeroV) | n <- [0..5]]
  reject run tag loop

-- A known singleton exposes the same recursive call as the direct
-- definition. Both the machine and its predictor should agree.
recursiveCallbacks :: Runner -> IO ()
recursiveCallbacks run = do
  let helper = "each f z [] = z; each f z (x:xs) = each f (f z x) xs"
      walk body = unlines ["walk [] n = n+1", "walk (y:ys) n = " ++ body,
                           "step (_, (s,PackFix xs)) = (s,walk xs 0)"]
      via body = helper ++ "\n" ++ walk body
      call = "each (\\r _ -> walk ys r) n "
      signature = "each :: (Nat -> Nat -> Nat) -> Nat -> List Nat -> Nat\n"
      compile = build run . tiny
      ids (code,clock) = (termId code,termId clock)
      outputs body answers = do
        result <- compile (via body)
        check result [(boundary (N 3) (N n),pairV (N 3) (N a)) | (n,a) <- zip [0..] answers]
  direct <- compile (walk "walk ys n")
  forM_ [ via (call ++ "[y]")
        , walk ("let " ++ helper ++ " in " ++ call ++ "[0]")
        , signature ++ via (call ++ "[0]")
        , via (call ++ "(if n == 0 then [0] else [0])")
        , via (call ++ "(snd (n,[0]))")
        , via ("case (n,[0]) of (_,as) -> " ++ call ++ "as")
        ] $ \src -> do
    actual <- compile src
    unless (ids direct == ids actual) (fail ("unexpected callback artifacts for " ++ src))
  outputs (call ++ "[0,0]") [1,2,4,8,16]
  -- A captured pair is available inside either arm. A joined pair
  -- must read the selected head, even when both arms have length one.
  outputs ("let xs = [0] in if n == 0 then each (\\r _ -> walk ys (r+1)) n xs " ++
           "else each (\\r _ -> walk ys (r+2)) n xs") [1,2,4,6,8]
  outputs "each (\\r a -> walk ys (r+a)) n (if n == 0 then [n+2] else [n+5])" [1,3,10,24,52]
  -- The empty case skips the callback, but arguments are strict.
  outputs "each (\\r _ -> walk (y:ys) r) n []" [1,0,0,0,0]
  reject run 96 (via (call ++ "[assert (\\_ -> False) 0]"))
  reject run 96 (via (call ++ "(if n == 0 then [0] else [assert (\\_ -> False) 0])"))
  reject run 90 (via "each (\\r _ -> walk (y:ys) r) n [0]")
  -- The callback consumes one outer cell. At a fixed level, each
  -- consumes the dynamic tail while the callback's capture stays put.
  outputs "each (\\r _ -> walk ys (r+1)) n ys" [1,0,1,4,15,64]
  let repeatN = "repeatN 0 f x = x; repeatN k f x = repeatN (k-1) f (f x)"
      nested = unlines
        [ repeatN, "walk 0 m x = x+1"
        , "walk k m x = repeatN m (walk (k-1) m) x"
        , "step ((n,m),_) = (walk n m 0,0)" ]
  -- Both inputs are runtime values. Include a count above the
  -- specializer's unfolding limit and a reset to the full count.
  powers <- compile nested
  check powers [(boundary (N n) (N m),pairV (N (m^n)) zeroV)
               | (n,m) <- [(0,0),(2,0),(3,2),(2,9),(9,1)]]
  -- A left child can have an arbitrarily long spine. With a chain
  -- down the left, all nonempty inputs here have spine length one.
  trees <- compile (unlines
    [ repeatN, "walk (PackFix []) m x = x+1"
    , "walk (PackFix (child:_)) m x = repeatN m (walk child m) x"
    , "step ((m,_),(_,t)) = (walk t m 0,0)" ])
  let chain = iterate (\x -> pairV x zeroV) zeroV
  check trees [(boundary (N 2) t,pairV (N answer) zeroV)
              | (t,answer) <- zip chain [1,2,4,8,16]]
  -- One tail call per tick makes an undercount visible at the final
  -- reset. Either the initial count or the reset value can be larger.
  grid <- compile (unlines
    [ "grid 0 0 m x = x"
    , "grid n 0 m x = grid (n-1) m m (x+1)"
    , "grid n j m x = grid n (j-1) m (x+1)"
    , "step ((n,m),_) = (grid n n m 0,0)" ])
  check grid [(boundary (N n) (N m),pairV (N (n*(m+2))) zeroV)
             | (n,m) <- [(0,0),(0,7),(8,0),(3,5),(5,11)]]
  -- A result can grow across levels. It cannot set the inner budget.
  reject run 90 (unlines
    [ repeatN, "walk 0 x = x+1", "walk k x = repeatN x (walk (k-1)) x"
    , "step ((n,m),_) = (walk n m,0)" ])
  reject run 90 ("walk k m x decreasing m\n" ++ nested)
  reject run 96 (via "each (\\r _ -> walk ys (assert (\\_ -> False) r)) n ys")
  reject run 90 (via "each (\\r _ -> walk (y:ys) r) n ys")
  reject run 90 (via (call ++ "(if n == 0 then [0] else [0,0])"))
  -- A successful use at [] cannot discharge the independent signature.
  reject run 90 (signature ++ "each f z [] = z; each f z (x:xs) = each f (f z x) (x:xs)\n" ++
                 walk (call ++ "[]"))

-- Tracing all live cells after each allocation is prohibitively slow
-- for the compiler itself. The reference machine records both totals
-- even when that traversal is disabled.
compilerCost :: Artifacts -> IO ()
compilerCost (code,clock) = do
  let predict = evalWith True clock
  forM_ [("malformed",zeroV),("rejection",tiny loop),("factorial",tiny factorial)] $ \(label,src) -> do
    let input = boundary zeroV src
        totals = measureTotals Digits code input
    checkTotals predict input totals
    putStrLn (label ++ " measured and predicted (time, allocation) " ++ show totals)

-- Exercise the accounting blocks directly. Source arithmetic normally
-- receives numerals, but every intrinsic is defined on arbitrary trees.
-- Both early stop and fuel exhaustion must charge the final split.
machineCosts :: IO ()
machineCosts = do
  client <- loadClient "self-host/Assemble.surface"
    [ "import Assemble", "import Core", "import MachineCode"
    , "step _ ="
    , "  let ops = map Use (indices 6)"
    , "      extra = [Test First Second First,Repeat (go Pass),Repeat (stop Pass)]"
    , "      root = Seq Second (fields (append ops extra))"
    , "  in case assemble (Object [] root) of"
    , "    Nothing -> (0,(4,[]))"
    , "    Just ((code,clock),t) -> (0,(0,(1,1,9,[code,clock]):map row (tableRows t)))" ]
  reply <- runBoth client "machine accounting" zeroV
  artifacts <- either fail pure (decodeBuild reply)
  let values = [zeroV,N 1,N 2,N 7,N 8,N 9, numbers 2 7,
                listV [zeroV,N 1,N 3],pairV zeroV (numbers 1 8)]
      answer a b = listV ([primVal p (pairV a b) | p <- allPrims] ++
                          [if isZero a then a else b,b,b])
  check artifacts [(boundary a b,answer a b) | a <- values,b <- values]

  -- Shared prefixes must charge every projection on every read.
  slots <- loadClient "self-host/Assemble.surface"
    [ "import Assemble", "import Core", "import MachineCode"
    , "step _ ="
    , "  let root = Seq (Seq Second Second) (fields [pick 64,pick 63,pick 64,pick 0])"
    , "  in case assemble (Object [] root) of"
    , "    Nothing -> (0,(4,[]))"
    , "    Just ((code,clock),t) -> (0,(0,(1,1,9,[code,clock]):map row (tableRows t)))" ]
  paths <- runBoth slots "shared projections" zeroV >>= either fail pure . decodeBuild
  check paths [(boundary zeroV (listV (map N [1..65])),listV (map N [65,64,65,1]))]

small :: IO ()
small = do
  machineCosts
  compiler <- loadStep "self-host/BuildMain.surface"
  let run = runner (cStep compiler)
      swap = "step (_, (s,i)) = (i,s)"
      verifyOnly src = run (checkBundle "Root" [("Root",src)] [("Prelude","")])
      example src expected = do
        putStrLn src
        result <- build run (tiny src)
        check result [(boundary (N n) (N m),expected n m) | (n,m) <- [(0,0),(4,3),(5,1)]]
  library <- verifyOnly "id x = x"
  unless (library == pairV zeroV zeroV) (fail ("library check failed " ++ diagnostic library))
  reject run 14 "id x = x"
  forM_ [("law wrong x = x + 1 == x",99),("step ((n,_),_) = (n / 0,0)",93)] $ \(src,k) -> do
    reply <- verifyOnly src
    unless (fstV reply == N 2 && map (fst . row) (fromListV (sndV reply)) == [80,k])
      (fail ("unexpected check reply " ++ diagnostic reply))
  -- Independent execution of the bootstrap in the two seed interpreters.
  result <- runBoth compiler swap (tiny swap)
  unless (isLeft (decodeStep result) && isLeft (decodeDigits result) &&
          isLeft (decodeBuild (listV [zeroV,listV [N 1,N 1,N 9,zeroV,N 1],N 3])))
    (fail "accepted a mismatched artifact header or missing predictor")
  artifacts <- either fail pure (decodeBuild result) >>= roundTrip
  let cells = [zeroV,N 3,pairV (N 2) zeroV,listV [N 4,N 1,N 7]]
  check artifacts [(boundary a b,pairV b a) | a <- cells,b <- cells]
  let large = 2^(96 :: Int)
  check artifacts [(boundary zeroV (N large),pairV (N large) zeroV)]
  -- Straddle digit boundaries, and make the result too large to scan
  -- one logical spine cell at a time.
  products <- build run (tiny "step ((n,m),_) = (n*m+n,n/(m+1))")
  check products [(boundary (N n) (N m),pairV (N (n*m+n)) (N (n `div` (m+1))))
                 | n <- [7,8,9,large-1,large,large+1], m <- [0,3,large]]
  smoke run 90
  recursiveCallbacks run
  -- Charge the split loop and both returns on odd and even inputs.
  spread <- build run (tiny (unlines
    [ "spread n decreasing n"
    , "spread n = if n < 2 then n else spread (n/2) + spread (n-n/2)"
    , "step ((n,_),_) = (spread n,0)" ]))
  check spread [(boundary (N n) zeroV,pairV (N n) zeroV) | n <- [0,1,2,7,16,31]]
  -- Each child decreases but the two ranks overlap. Linear fuel
  -- would stop the machine before it could return all 256 leaves.
  overlap <- build run (tiny (unlines
    [ "f n decreasing n", "f 0 = 1", "f n = f (n-1) + f (n-1)"
    , "step ((n,_),_) = (f n,0)" ]))
  check overlap [(boundary (N 8) zeroV,numbers 256 0)]
  example "step ((n,m),_) = (n / (m+1),n % (m+1))" $ \n m ->
    pairV (N (n `div` (m+1))) (N (n `mod` (m+1)))
  example "step ((n,m),_) = (n*m+1,if n == m then 87 else n-m)" $ \n m ->
    pairV (N (n*m+1)) (N (if n == m then 87 else n - min n m))
  example "step ((n,_),_) = (f n,0); f 0 = 1; f n = g (n-1); g 0 = 2; g n = f (n-1)" $ \n _ ->
    numbers (if even n then 1 else 2) 0
  example "step ((n,_),_) = (f n,0); f 0 = 1; f n = f (n-1)+f (n-1)" $ \n _ ->
    pairV (N (2^n)) zeroV
  example "step ((n,m),_) = (g n m,0); g a b decreasing b; g a 0 = a; g a b = g b (a%b)" $ \n m ->
    pairV (N (gcd n m)) zeroV
  example "step ((n,m),_) = (g (n,m),0); g (a,b) decreasing b; g (a,0) = a; g (a,b) = g (b,a%b)" $ \n m ->
    pairV (N (gcd n m)) zeroV
  example (unlines
    [ "data T = E | B T T"
    , "size E = 0"
    , "size (B l r) = 1 + size l + size r"
    , "grow 0 t = t"
    , "grow n t = grow (n-1) (B t t)"
    , "step ((n,_),_) = (size (grow n E),0)" ]) $ \n _ ->
    pairV (N (2^n-1)) zeroV
  example "step ((n,m),_) = (f [n,m],0); f [] = 0; f (x:xs) = (if x > 2 then f xs else 4) + x" $ \n m ->
    pairV (N (n + if n > 2 then m + (if m > 2 then 0 else 4) else 4)) zeroV
  trees <- build run (tiny "step (_, (s,i)) = (same i s,withNat 0 (\\x -> x+1) i)")
  check trees [(boundary a b,pairV (if a == b then N 1 else zeroV) (maybe zeroV (N . (+1)) (asNat b)))
               | a <- cells,b <- cells]
  reject run 93 "step ((n,m),_) = (n/m,0)"
  reject run 99 "step = snd; law bad x = x+1 == x"
  putStrLn "Matched step execution and bounded measured digits costs"

examples :: Runner -> [String] -> IO ()
examples run names = do
  let dir = "examples/surface"
      inputs = [zeroV,N 2,listV [N 1,N 3,N 5],numbers 2 1]
  files <- readSources dir
  let available = [n | (n,src) <- files,any ("step " `isPrefixOf`) (lines src)]
  forM_ (if null names then available else names) $ \name -> do
    putStrLn name
    ref <- compileFile (dir </> name <.> "surface") >>= either fail pure
    artifacts <- build run (bundle name files libraryFiles)
    let expected = evalWith True (cStep ref)
        inputsFor s = [boundary s i | i <- inputs]
        resumed = fstV (expected (boundary (N 2) (N 1)))
    check artifacts [(x,expected x) | x <- inputsFor (N 2) ++ inputsFor resumed]

-- Check the particular diagnostic. A work limit or a different
-- rejection is a regression even if both compilers reject the file.
negativeTags :: [(String,Int)]
negativeTags = [(name,tag) | (tag,names) <-
  [ (14, ["bad_unbound"])
  , (60, ["bad_area","bad_post"])
  , (61, ["bad_fundata"])
  , (89, ["bad_fuel_cycle"])
  , (90, ["bad_circular_measure","bad_cyclic","bad_erased_call","bad_loop",
          "bad_match_capture","bad_match_parent","bad_measure","bad_mutual_positions","bad_proof_cycle"])
  , (91, ["bad_closure","bad_mutual_closure"])
  , (92, ["bad_cover","bad_shadow_nomatch"])
  , (93, ["bad_mod"])
  , (96, ["bad_add_overflow","bad_ann","bad_branch_fact","bad_induct","bad_induct_base",
          "bad_induct_capture","bad_induct_length","bad_induct_step","bad_integer_interval",
          "bad_integer_witness","bad_known_guard","bad_match_obligation","bad_nested_annotation",
          "bad_remainder_branch","bad_reversed_remainder","bad_text_range","bad_text_surrogate"])
  ], name <- names]

data CaseResult = Matched Int | Rejected

cases :: Runner -> [String] -> IO ()
cases run names = do
  let dir = "test/cases"
  files <- readSources dir
  let allCases = [n | (n@(c:_),_) <- files, isLower c]
  results <- forM (if null names then allCases else names) $ \name -> do
    putStrLn name
    src <- maybe (fail ("unknown case " ++ name)) pure (lookup name files)
    let directive prefix = [s | line <- lines src, Just s <- [stripPrefix prefix line]]
        inputs = directive "-- input: "
        outputs = directive "-- output: "
        problem msg = fail (name ++ " " ++ msg)
    seed <- compileFile (dir </> name <.> "surface")
    reply <- run (bundle name files libraryFiles)
    let accepted = isZero (fstV reply)
        rejected = case (lookup name negativeTags, map row (fromListV (sndV reply))) of
          (Just tag,[(80,owner),(k,_)]) | fstV reply == N 2 && decodeText owner == name && tag == k -> pure ()
          _ -> problem ("unexpected rejection " ++ diagnostic reply)
    case (directive "-- expect-error: ",seed) of
      ([msg],Left err) | isInfixOf msg err ->
        if accepted then problem "accepted invalid program" else rejected >> pure Rejected
      ([],Right reference) -> do
        unless accepted (problem ("unexpected rejection " ++ diagnostic reply))
        unless (length inputs == length outputs && not (null inputs)) (problem "bad test directives")
        (code,_) <- either problem pure (decodeBuild reply)
        Matched <$> either problem pure (compareStream (cStep reference) code inputs outputs)
      (_,Left err) -> problem ("unexpected seed error " ++ err)
      _ -> problem "seed accepted an invalid case or malformed directives"
  let counts = [n | Matched n <- results]
  putStrLn ("Matched " ++ show (length counts) ++ " programs on " ++ show (sum counts) ++
            " steps, " ++ show (length [() | Rejected <- results]) ++ " rejections")

-- Each bootstrap stage runs in a fresh process. Freeze the source before
-- compiling stage 1, including the exact library texts in the request.
type Snapshot = ([(String,String)],[(String,String)])

change :: Snapshot -> Snapshot
change (files,libs) = (map edit files,libs)
  where
    edit ("Ranks",src) = ("Ranks",replaceTag src)
    edit file = file
    replaceTag [] = error "missing recursive diagnostic"
    replaceTag text@(c:cs) = case stripPrefix "Invalid p 90 n" text of
      Just rest -> "Invalid p 190 n" ++ rest
      Nothing -> c:replaceTag cs

stage :: FilePath -> String -> IO ()
stage dir label = do
  let file name = dir </> name
      readCore name = readFile (file (name ++ ".core")) >>= either fail pure . parseTerm
      out = file label
  (files,libs) <- read <$> readFile (file "snapshot") :: IO Snapshot
  if label == "one" then do
    compiler <- loadStep (file "src" </> "BuildMain.surface")
    writeFile (out ++ ".core") (printTerm "step" (cStep compiler))
  else do
    source <- readCore (if label == "two" then "one" else "two")
    let (sources,library) = if label == "changed" then change (files,libs) else (files,libs)
    (code,clock) <- build (runner source) (bundle "BuildMain" sources library)
    writeFile (out ++ ".core") (printTerm "step" code)
    writeFile (out ++ ".cost.core") (digitsFile clock)
    parsed <- readCore label
    price <- readFile (out ++ ".cost.core") >>= either fail pure . parsePredictor
    let stepId = termId parsed
        costId = termId (predictionTerm price)
        ids = show (stepId,costId,predictionModel price,schema price)
    unless (stepId == termId code && costId == termId clock &&
            predictionModel price == Digits && schema price == Standard)
      (fail ("invalid saved artifacts at " ++ label))
    putStrLn (label ++ " " ++ ids)
    writeFile (out ++ ".ids") ids
    smoke (runner parsed) (if label == "changed" then 190 else 90)
    when (label == "two") (compilerCost (parsed,predictionTerm price))

rebuild :: FilePath -> IO ()
rebuild dir = do
  exe <- getExecutablePath
  createDirectory dir
  createDirectory (dir </> "src")
  files <- readSources "self-host"
  forM_ files $ \(name,src) -> writeFile (dir </> "src" </> name <.> "surface") src
  writeFile (dir </> "snapshot") (show (files,libraryFiles))
  forM_ ["one","two","three","changed"] $ \label -> callProcess exe ["--stage",dir,label]
  expected <- readFile (dir </> "two.ids")
  actual <- readFile (dir </> "three.ids")
  changed <- readFile (dir </> "changed.ids")
  unless (expected == actual) (fail "self-build identities differ")
  when (expected == changed) (fail "edited source did not change the compiler")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let withCompiler Nothing f = loadStep "self-host/BuildMain.surface" >>= f . runner . cStep
      withCompiler (Just path) f = readFile path >>= either fail (f . runner) . parseTerm
      options path ("--cases":names) = withCompiler path (\run -> cases run names)
      options path ("--typed":dir:names) = withCompiler path (\run -> typedParity run dir names)
      options _ _ = fail "expected --cases [NAME ...] or --typed DIR [--rejects] [NAME ...]"
  case args of
    [] -> small
    "--compiler":path:rest -> options (Just path) rest
    "--cases":_ -> options Nothing args
    "--typed":_ -> options Nothing args
    "--examples":names -> do
      seed <- loadStep "self-host/BuildMain.surface"
      examples (runner (cStep seed)) names
    ["--cost",base] -> do
      code <- readFile (base ++ ".core") >>= either fail pure . parseTerm
      price <- readFile (base ++ ".cost.core") >>= either fail pure . parsePredictor
      unless (predictionModel price == Digits && schema price == Standard)
        (fail "expected a standard digits predictor")
      compilerCost (code,predictionTerm price)
    ["--rebuild",dir] -> rebuild dir
    ["--stage",dir,label] | label `elem` ["one","two","three","changed"] -> stage dir label
    _ -> fail "usage: build-test [[--compiler STEP.core] (--cases | --typed DIR [--rejects]) [NAME ...] | --examples [NAME ...] | --cost COMPILER_BASE | --rebuild NEW_DIRECTORY]"
