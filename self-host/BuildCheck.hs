-- End-to-end checks for the compiler on source bundles.
module Main (main) where

import Control.Monad (forM_, unless, when)
import Data.Either (isLeft)
import Data.List (isPrefixOf, stripPrefix)
import System.Directory (createDirectory)
import System.Environment (getArgs, getExecutablePath)
import System.FilePath ((</>), (<.>))
import System.IO (hSetBuffering, BufferMode(..), stdout)
import System.Process (callProcess)
import Core.Content (termId)
import Core.Cost (Cost(..), Model(..), measureFresh, measureAllocation)
import Core.Eval (evalWith, inheritedSpace)
import Core.Report
import Core.Term (Term)
import Core.Text (printTerm, parseTerm)
import Core.Value
import CoreReply
import SourceBundle
import StepChecks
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

check :: Artifacts -> [(Val,Val)] -> IO ()
check (code,clock) samples = do
  let predict = evalWith True clock
  forM_ samples $ \(input,want) -> do
    let (actual,Cost work fresh) = measureFresh Digits code input
        allocation = measureAllocation Digits code input
        inherited = inheritedSpace input
    unless (actual == want) (fail (show (input,want,actual)))
    report <- either fail pure (decodeReport Standard (predict input))
    unless (lookupBound "time" report >= Just work &&
            lookupBound "space" report >= Just (inherited+fresh) &&
            lookupBound "space" report >= Just (inherited+allocation))
      (fail (show (input,work,fresh,allocation,inherited,report)))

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
loop = "step = snd; loop x = loop x"

smoke :: Runner -> Int -> IO ()
smoke run tag = do
  artifacts <- build run (tiny factorial)
  check artifacts [(boundary (N n) zeroV,pairV (N (product [1..n])) zeroV) | n <- [0..5]]
  reject run tag loop

small :: IO ()
small = do
  compiler <- loadStep "self-host/BuildMain.surface"
  let run = runner (cStep compiler)
      swap = "step (_, (s,i)) = (i,s)"
      example src expected = do
        putStrLn src
        result <- build run (tiny src)
        check result [(boundary (N n) (N m),expected n m) | (n,m) <- [(0,0),(4,3),(5,1)]]
  -- Independent execution of the bootstrap in the two seed interpreters.
  result <- runBoth compiler swap (tiny swap)
  unless (isLeft (decodeStep result) && isLeft (decodeDigits result) &&
          isLeft (decodeBuild (listV [zeroV,listV [N 1,N 1,N 9,zeroV,N 1],N 3])))
    (fail "accepted a mismatched artifact header or missing predictor")
  artifacts <- either fail pure (decodeBuild result) >>= roundTrip
  let cells = [zeroV,N 3,pairV (N 2) zeroV,listV [N 4,N 1,N 7]]
  check artifacts [(boundary a b,pairV b a) | a <- cells,b <- cells]
  smoke run 90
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
  getArgs >>= \args -> case args of
    [] -> small
    "--examples":names -> do
      seed <- loadStep "self-host/BuildMain.surface"
      examples (runner (cStep seed)) names
    ["--rebuild",dir] -> rebuild dir
    ["--stage",dir,label] | label `elem` ["one","two","three","changed"] -> stage dir label
    _ -> fail "usage: build-test [--examples [NAME ...] | --rebuild NEW_DIRECTORY]"
