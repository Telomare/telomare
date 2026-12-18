-- Build with run.sh. Both compilers use the same front-end tests and inputs.
module Study (main, trees, measure, checkIndex, groups, buckets) where

import Control.Monad (forM, forM_, unless, when)
import Data.List (intercalate, isInfixOf, isPrefixOf, sort, stripPrefix)
import Numeric.Natural (Natural)
import System.Directory (listDirectory)
import System.Environment (getArgs)
import System.FilePath ((</>), takeExtension, takeBaseName)
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)

import qualified Backend.Arena as A
import Core.Content (termId)
import Core.Eval (evalWith)
import Core.Term (termSize)
import Core.Value
import qualified Main as Oracle
import Surface.Compile (Compiled, cStep, compileFile)

-- Detect accidental changes to accepted programs and expected diagnostics.
manifest :: IO String
manifest = do
  files <- sort <$> listDirectory "test/cases"
  results <- forM [f | f <- files, any (`isPrefixOf` f) ["ok_", "bad_"],
                       takeExtension f == ".surface"] $ \file -> do
    let path = "test/cases" </> file
    src <- readFile path
    compiled <- compileFile path
    case (compiled, [s | l <- lines src, Just s <- [stripPrefix "-- expect-error: " l]]) of
      (Right c, []) -> pure (file ++ " " ++ show (termId (cStep c)))
      (Left err, [want]) | want `isInfixOf` err -> pure (file ++ " rejected " ++ want)
      (Left err, _) -> fail (file ++ " " ++ err)
      _ -> fail ("unexpected success on " ++ file)
  pure (unlines results)

checkProofs :: FilePath -> Bool -> IO ()
checkProofs dir trial = do
  let accept file = do
        c <- compileFile (dir </> file) >>= either fail pure
        putStrLn (file ++ " Core nodes " ++ show (termSize (cStep c)))
      reject file messages = do
        result <- compileFile (dir </> file)
        case result of
          Left err | all (`isInfixOf` err) messages -> pure ()
          Left err -> fail err
          Right _ -> fail ("unexpected success on " ++ file)
  reject "Caller.surface" ["the value must satisfy its annotation"]
  accept "First.surface"
  if trial then accept "Order.surface"
           else reject "Order.surface" ["@Order.count", "too many cases"]

-- Every tree up to seven nodes, then malformed elements hidden inside
-- otherwise valid requests. The host supplies exact sizes for each.
trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV x y | k <- [0..n-1], x <- trees k, y <- trees (n-1-k)]

probeBoundary :: Compiled -> IO ()
probeBoundary compiled = do
  let run = evalWith True (cStep compiled)
      small = concatMap trees [0..7]
      inputs = small ++ [pairV (N 1) (listV [N 97,x,N 98]) | x <- small]
      valid input = fstV input == N 1 && all scalar (fromListV (sndV input))
      scalar (N n) = n <= 1114111 && (n < 55296 || n > 57343)
      scalar _ = False
  forM_ inputs $ \input -> do
    let v = run (Oracle.boundary input)
        status = fstV (sndV v)
        ok | valid input = status == zeroV || status == N 2
           | otherwise = sndV v == pairV (N 1) zeroV
    unless (fstV v == zeroV && ok) (fail ("bad request classification " ++ show input))
  putStrLn ("Checked " ++ show (length inputs) ++ " boundary cases")

groups :: Int -> (a -> Natural) -> [a] -> [(Natural,[a])]
groups _ _ [] = []
groups n width xs = let (part,more) = splitAt n xs
                    in (sum (map width part),part) : groups n width more

buckets :: Show a => [a] -> String
buckets xs = "buckets =\n  [" ++ intercalate ",\n   " (map show xs) ++ "]\n"

-- Recover the pre-index table for the historical comparisons.
pinnedRuns :: IO [Natural]
pinnedRuns = do
  table <- readFile "self-host/Classes.surface"
  let blocks = read (dropWhile (/= '[') table) :: [(Natural,[(Natural,[Natural])])]
  pure (concatMap snd (concatMap snd blocks))

checkIndex :: FilePath -> ([Natural] -> String) -> IO ()
checkIndex dir generate = do
  runs <- pinnedRuns
  let width r = r `div` 5
      limits = scanl (\n r -> n + width r) 128 runs
      ends start r = [(start,r `mod` 5),(start + width r - 1,r `mod` 5)]
      probes = concat (zipWith ends limits runs) ++ [(last limits,0),(1114111,0)]
      (points,expected) = unzip probes
  writeFile (dir </> "Classes.surface") (generate runs)
  let path = dir </> "Lookup.surface"
  writeFile path "import Scanner\nstep (_,(_,i)) = (0,map (compose classify spine) (forest i))\n"
  c <- compileFile path >>= either fail pure
  let result = evalWith True (cStep c) (Oracle.boundary (listV (map N points)))
  unless (result == pairV zeroV (listV (map N expected))) (fail "wrong Unicode classification")
  putStrLn ("Checked " ++ show (length probes) ++ " Unicode range endpoints")

measure :: Bool -> FilePath -> Compiled -> IO ()
measure full path compiled = do
  let term = cStep compiled
      name = takeBaseName path
      run = evalWith True term
  putStrLn (path ++ " Core nodes " ++ show (termSize term))
  (program, forecast) <- either (fail . show) pure (A.prepareForecast term)
  forM_ ["examples/counter.surface","examples/tictactoe.surface","lib/Prelude.surface"] $ \file -> do
    src <- readFile file
    let input = Oracle.request src
        count = A.dispatchInstructions (forecast zeroV input)
        limits = A.defaultLimits{A.instructions = fromIntegral count}
    putStrLn (name ++ " " ++ file ++ " " ++ show count)
    when full $ do
      session <- A.open limits program >>= either (fail . show) pure
      (out,info) <- A.advanceVal session input >>= either (fail . show) pure
      unless (A.statePairs info == 0 && run (Oracle.boundary input) == pairV zeroV out) $
        fail ("arena disagreement on " ++ file)
  when full $ do
    forM_ ['a','λ','中','😀'] $ \c -> do
      let input = Oracle.request ("--" ++ replicate 32 c)
      putStrLn ("Comment " ++ [c] ++ " " ++ show (A.dispatchInstructions (forecast zeroV input)))
    Oracle.checkLexer compiled
    probeBoundary compiled

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  [work,mode] <- getArgs
  runs <- pinnedRuns
  forM_ ["normal","seed"] $ \dir ->
    writeFile (work </> dir </> "Classes.surface") ("runs = " ++ show runs ++ "\n")
  checkProofs (work </> "normal") (mode == "trial")
  results <- manifest
  let build path = compileFile path >>= either fail pure
      variant dir name = work </> dir </> (name ++ ".surface")
      layout = variant "seed" "Main"
  normal <- build (variant "normal" "Main")
  writeFile (work </> mode ++ ".txt") (results ++ "lexer " ++ show (termId (cStep normal)) ++ "\n")
  case mode of
    "stock" -> do
      outcome <- compileFile layout
      case outcome of
        Left err | "@Layout.walk" `isInfixOf` err && "too many cases" `isInfixOf` err -> putStrLn err
        _ -> fail "expected the reordered layout proof to exhaust its budget"
      forM_ ["Decode","Classify","Scan","LayoutOnly"] $ \stage -> do
        let f = variant "normal" stage
        build f >>= measure False f
      measure True (variant "normal" "Main") normal
      forM_ ["Sized","Points"] $ \decoder -> do
        let f = variant "normal" decoder
        build f >>= measure True f
      checkIndex (work </> "buckets") (buckets . groups 32 (`div` 5))
      let indexed = variant "buckets" "Points"
      build indexed >>= measure True indexed
    "trial" -> do
      forM_ [layout,variant "seed" "Points"] $ \f -> build f >>= measure True f
    _ -> fail "expected stock or trial"
