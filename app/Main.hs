module Main (main) where

import Control.Monad (unless, when)
import Data.List (intercalate, isPrefixOf, isSuffixOf)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (die, exitFailure)
import System.FilePath (takeBaseName, takeDirectory, (</>), (<.>))
import System.IO
import ArenaHost (arenaHost)
import qualified Backend.Arena as A
import Options (Run(..), buildOptions, runOptions)

import Core.Cost
import Core.Report
import Core.Eval
import Core.Term
import Core.Text
import Core.Value
import Surface.Compile
import Surface.IR

usage :: String
usage = unlines
  [ "newlang: compiler for a total language with a point-free core"
  , ""
  , "  newlang build FILE.nl [-o DIR] [--schema S] [--model M]   compile to FILE.core and FILE.cost.core"
  , "  newlang check FILE.nl            compile, report errors and warnings only"
  , "  newlang arena-cost FILE STATE INPUT    forecast one arena step (experimental)"
  , "  newlang run FILE [options]       run a program (.nl or .core) as a host:"
  , "                                   one input value per line on stdin,"
  , "                                   one output per line on stdout"
  , "      --backend NAME     arena (default) or interpreter"
  , "      --state VALUE      initial state (default 0)"
  , "    Interpreter options (select interpreter when --backend is omitted)"
  , "      --cost             print model bounds before each step"
  , "      --schema S         standard (default) or allocation for build and run"
  , "      --measure          print the step's exact cost under the model"
  , "      --model M          reference (default) or digits for build and run"
  , "      --budget N         reject steps whose time bound exceeds N (15.5)"
  , "    Arena options"
  , "      --jobs N           workers for state-preserving unchecked steps (default 1)"
  , "      --cells N          value arena capacity (65536)"
  , "      --bank-words N     64-bit words per scratch bank (256)"
  , "      --input-bytes N    UTF-8 bytes per record (1048576)"
  , "      --parse-slots N    pending values and delimiters (65536)"
  , "      --output-bytes N   ASCII bytes per output (1048576)"
  , "      --instructions N   flat instructions per step (2000000)"
  , "    Checked arena options (experimental, --checked)"
  , "      --max-work N         dispatch work units per record (required)"
  , "      --max-space N        logical payload bytes per record (required)"
  , "      --array-bytes N      combined session array cap (required)"
  , "      --prediction-fuel N  simulation units per record (2000000)"
  , "      --prediction-cells N scratch cells (defaults to --cells)"
  , "      --prediction-words N scratch bank width (defaults to --bank-words)"
  , "      --show-demand        report successful steps on stderr"
  , "  newlang eval FILE.core VALUE     apply a core term to a value"
  , "  newlang ir FILE.nl               show the first-order intermediate form"
  , ""
  , "Values: 12, (a, b), [a, b, c], \"text\"."
  ]

main :: IO ()
main = do
  args <- getArgs
  case args of
    "build" : rest -> do
      (file, output, model, schema) <- orDie (buildOptions rest)
      c <- loadSurface file
      let p = predictorFor model schema (cStep c)
          dir = maybe (takeDirectory file) id output
          base = dir </> takeBaseName file
      createDirectoryIfMissing True dir
      writeFile (base <.> "core") (printTerm "step" (cStep c))
      writeFile (base <.> "cost.core") (printPredictor p)
      putStrLn (base <.> "core" ++ ": " ++ show (termSize (cStep c)) ++ " term nodes")
      putStrLn (base <.> "cost.core" ++ ": " ++ show (termSize (predictionTerm p)) ++ " term nodes, "
                ++ show (dagSize (predictionTerm p)) ++ " distinct")
    "run" : rest -> do
      (file, opts) <- orDie (runOptions rest)
      case opts of
        Arena limits seed checked jobs -> do
          program <- if ".nl" `isSuffixOf` file then Right <$> loadSurface file else Left <$> loadStep file
          arenaHost limits seed checked jobs program
        Interpreter model schema costs measured budget seed -> do
          step <- loadStep file
          host step (predictorFor model schema step) costs measured budget seed
    ["--help"] -> putStr usage
    ["arena-cost",file,state,input] -> do
      term <- loadStep file
      s <- orDie (parseVal state)
      i <- orDie (parseVal input)
      (_,estimate) <- either (die . show) pure (A.prepareForecast term)
      let f = estimate s i
      f `seq` putStrLn ("forecast " ++ A.forecastModel)
      mapM_ (\(label,value) -> putStrLn (label ++ " " ++ show value))
        [ ("dispatch-work",A.dispatchWork f), ("dispatch-cells",A.dispatchCells f)
        , ("dispatch-instructions",A.dispatchInstructions f)
        , ("entry-cells",A.entryCells f), ("fresh-cells",A.freshCells f)
        , ("capacity-cells",A.capacityCells f), ("bank-words",A.scratchWords f)
        , ("output-bytes",A.resultBytes f) ]
    "arena-cost" : _ -> die "usage: newlang arena-cost FILE STATE INPUT"
    _ | any ("--" `isPrefixOf`) args -> die "options are supported only for run and build"
    ["check", file] -> do
      _ <- loadSurface file
      putStrLn "ok"
    ["eval", file, v] -> do
      src <- readFile file
      apply <- case parsePredictor src of
        Right p -> pure (preparePredictor p)
        Left _ -> evalWith True <$> orDie (parseTerm src)
      x <- orDie (parseVal v)
      putStrLn (showVal (apply x))
    ["ir", file] -> do
      c <- compileFile file >>= orDie
      putStr (ppProgram (cErased c))
    ["ir-full", file] -> do
      l <- loadProgram file >>= orDie
      c <- orDie (compileLoaded l)
      putStr (ppProgram (cIR c))
    _ -> putStr usage

orDie :: Either String a -> IO a
orDie (Left e) = hPutStrLn stderr e >> exitFailure
orDie (Right a) = pure a

loadSurface :: FilePath -> IO Compiled
loadSurface file = do
  c <- compileFile file >>= orDie
  mapM_ (hPutStrLn stderr) (cWarnings c)
  pure c

loadStep :: FilePath -> IO Term
loadStep file
  | ".nl" `isSuffixOf` file = cStep <$> loadSurface file
  | otherwise = readFile file >>= orDie . parseTerm

-- Interpreter host. Measurement executes the selected cost machine.
host :: Term -> Predictor -> Bool -> Bool -> Maybe Integer -> Val -> IO ()
host step cost costs measured budget s0 = do
  let model = predictionModel cost
      stepCode = evalWith (model == Digits) step
      predict = preparePredictor cost
      loop s = do
        eof <- isEOF
        unless eof $ do
          line <- getLine
          if all (`elem` " \t") line then loop s else do
            i <- orDie (parseVal line)
            let x = pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)
            over <- if costs || budget /= Nothing
              then do
                report <- orDie (decodeReport (schema cost) (predict x))
                when costs $
                  hPutStrLn stderr ("bound:    " ++ intercalate ", " [name ++ " " ++ show n | (name,n) <- fields report]
                                    ++ "  (" ++ modelName (predictionModel cost) ++ " model)")
                case lookupBound "time" report of
                  Nothing -> orDie (Left "cost report lacks time")
                  Just t -> pure (maybe False (toInteger t >) budget)
              else pure False
            if over
              then do
                hPutStrLn stderr "rejected: the time bound exceeds the budget"
                loop s
              else do
                r <- if measured
                  then do
                    let (r, Cost t sp) = measure model step x
                    hPutStrLn stderr ("measured: time " ++ show t ++ ", space " ++ show sp
                                      ++ "  (" ++ modelName model ++ " model)")
                    pure r
                  else pure (stepCode x)
                putStrLn (showVal (sndV r))
                hFlush stdout
                loop (fstV r)
  loop s0
