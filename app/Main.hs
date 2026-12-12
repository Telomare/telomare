module Main (main) where

import Control.Monad (unless, when)
import Data.List (isSuffixOf)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.FilePath (takeBaseName, takeDirectory, (</>), (<.>))
import System.IO

import Core.Cost
import Core.CostProgram (costProgram)
import Core.Eval
import Core.Opt (simplify)
import Core.Term
import Core.Text
import Core.Value
import Surface.Compile
import Surface.IR

usage :: String
usage = unlines
  [ "newlang: compiler for a total language with a point-free core"
  , ""
  , "  newlang build FILE.nl [-o DIR]   compile to FILE.core and FILE.cost.core"
  , "  newlang check FILE.nl            compile, report errors and warnings only"
  , "  newlang run FILE [options]       run a program (.nl or .core) as a host:"
  , "                                   one input value per line on stdin,"
  , "                                   one output per line on stdout"
  , "      --cost             print the cost program's bound before each step"
  , "      --measure          print the step's exact cost under the model"
  , "      --model M          reference (default) or digits"
  , "      --budget N         reject steps whose time bound exceeds N (15.5)"
  , "      --state VALUE      initial state (default 0)"
  , "  newlang eval FILE.core VALUE     apply a core term to a value"
  , "  newlang ir FILE.nl               show the first-order intermediate form"
  , ""
  , "Values: 12, (a, b), [a, b, c], \"text\"."
  ]

main :: IO ()
main = do
  args <- getArgs
  case args of
    "build" : file : rest -> do
      c <- compileFile file >>= orDie
      mapM_ (hPutStrLn stderr) (cWarnings c)
      let dir = case rest of
            ["-o", d] -> d
            _ -> takeDirectory file
          base = dir </> takeBaseName file
      createDirectoryIfMissing True dir
      writeFile (base <.> "core") (printTerm "step" (cStep c))
      writeFile (base <.> "cost.core") (printTerm "cost" (cCost c))
      putStrLn (base <.> "core" ++ ": " ++ show (termSize (cStep c)) ++ " term nodes")
      putStrLn (base <.> "cost.core" ++ ": " ++ show (termSize (cCost c)) ++ " term nodes, "
                ++ show (dagSize (cCost c)) ++ " distinct")
    ["check", file] -> do
      c <- compileFile file >>= orDie
      mapM_ (hPutStrLn stderr) (cWarnings c)
      putStrLn "ok"
    "run" : file : opts -> do
      (step, cost) <- loadTerms file
      host step cost opts
    ["eval", file, v] -> do
      t <- readFile file >>= orDie . parseTerm
      x <- orDie (parseVal v)
      putStrLn (showVal (evalWith True t x))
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

-- | The program and its cost program, from source or from a core file.
loadTerms :: FilePath -> IO (Term, Term)
loadTerms file
  | ".nl" `isSuffixOf` file = do
      c <- compileFile file >>= orDie
      mapM_ (hPutStrLn stderr) (cWarnings c)
      pure (cStep c, cCost c)
  | otherwise = do
      t <- readFile file >>= orDie . parseTerm
      pure (t, simplify (costProgram t))

-- | A host (item 8): it keeps the state, supplies exact sizes (15.1.4) and
-- decides when to stop (8.6).
host :: Term -> Term -> [String] -> IO ()
host step cost opts = do
  let flag f = f `elem` opts
      opt f = case dropWhile (/= f) opts of
        _ : v : _ -> Just v
        _ -> Nothing
  model <- case opt "--model" of
    Nothing -> pure Reference
    Just "reference" -> pure Reference
    Just "digits" -> pure Digits
    Just m -> orDie (Left ("unknown cost model " ++ m))
  s0 <- maybe (pure zeroV) (orDie . parseVal) (opt "--state")
  let budget = (read <$> opt "--budget") :: Maybe Integer
      stepCode = evalWith (model == Digits) step
      loop s = do
        eof <- isEOF
        unless eof $ do
          line <- getLine
          if all (`elem` " \t") line then loop s else do
            i <- orDie (parseVal line)
            let x = pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)
                bound = evalWith True cost x
                bt = fstV bound
                bs = sndV bound
            when (flag "--cost") $
              hPutStrLn stderr ("bound:    time " ++ showVal bt ++ ", space " ++ showVal bs)
            let over = case (budget, asNat bt) of
                  (Just b, Just t) -> toInteger t > b
                  _ -> False
            if over
              then do
                hPutStrLn stderr "rejected: the time bound exceeds the budget"
                loop s
              else do
                r <- if flag "--measure"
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
