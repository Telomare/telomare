-- runghc -isrc experiments/surface/CheckSelection.hs
module Main where

import Control.Exception (bracket)
import Control.Monad (forM_, replicateM, unless)
import Core.Value (listV, natV, parseVal)
import Data.List (isInfixOf, isPrefixOf)
import Numeric.Natural (Natural)
import System.Directory (getTemporaryDirectory, removeFile)
import System.Exit (ExitCode(..))
import System.IO (openTempFile, hClose, hPutStr)
import System.Process (readProcess, readProcessWithExitCode)

lists :: Int -> [a] -> [[a]]
lists n xs = concat [replicateM k xs | k <- [0..n]]

-- These are observations about today's compiler. A future prover could
-- succeed without the law or at more specializations.
probe :: String -> [String] -> IO ()
probe label src = do
  tmp <- getTemporaryDirectory
  bracket (openTempFile tmp "Selection.surface") (\(file,h) -> hClose h >> removeFile file) $
    \(file,h) -> do
      hPutStr h (unlines src)
      hClose h
      (code,out,err) <- readProcessWithExitCode "result/bin/newlang" ["check",file] ""
      case code of
        ExitSuccess -> putStrLn (label ++ " accepted")
        ExitFailure _ | "cannot prove" `isInfixOf` (out ++ err) ->
          putStrLn (label ++ " proof failed")
        _ -> fail (out ++ err)

main :: IO ()
main = do
  let cases = lists 3 (lists 2 [0,1,2 :: Natural])
      program = "experiments/surface/Selection.surface"
  forM_ ["arena","interpreter"] $ \backend -> do
    rows <- lines <$> readProcess "result/bin/newlang" ["run",program,"--backend",backend]
                       (unlines (map show cases))
    unless (length cases == length rows) (fail ("wrong row count on " ++ backend))
    forM_ (zip cases rows) $ \(input,row) -> do
      let expected = listV [natV x | x:_ <- input]
      unless (parseVal row == Right expected) $
        fail (backend ++ " on " ++ show input ++ " got " ++ row ++ " expected " ++ show expected)
    putStrLn (backend ++ " passed " ++ show (length cases) ++ " lists of lists")
  src <- lines <$> readFile program
  let omitLaw = filter (not . isInfixOf "ensures")
      constant = takeWhile (not . isPrefixOf "heads ") src ++
                 ["step (_, (s, xs)) = (s, keep (map rawList (rawList xs)))"]
  probe "heads without the result law" (omitLaw src)
  probe "selection alone with the law" constant
  probe "selection alone without the law" (omitLaw constant)
