-- Interactive two-player Tic-Tac-Toe host in Haskell using generated bindings.
module Main (main) where

import qualified Backend.Arena as A
import Data.Char (isDigit, isSpace)
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import System.Exit (ExitCode(..), die, exitWith)
import System.IO (hFlush, isEOF, stdout)
import Text.Read (readMaybe)
import TicTacToe

parseInput :: String -> Input
parseInput raw = case trim raw of
  "" -> BadInput
  s | s `elem` ["q", "Q", "quit", "exit"] -> Quit
    | all isDigit s, Just n <- readMaybe s -> Play n
    | otherwise -> BadInput
  where
    trim = reverse . dropWhile isSpace . reverse . dropWhile isSpace

runActions :: [Action] -> IO Bool
runActions [] = pure True
runActions (a:as) = case a of
  Print txt -> TIO.putStr txt >> hFlush stdout >> runActions as
  Prompt txt -> TIO.putStr txt >> hFlush stdout >> runActions as
  Exit 0 -> exitWith ExitSuccess
  Exit n -> exitWith (ExitFailure (fromIntegral n))

main :: IO ()
main = do
  prog <- loadProgram "examples/tictactoe.surface" >>= either die pure
  session <- open A.defaultLimits prog >>= either (die . show) pure
  let dispatch inp = do
        actions <- step session inp >>= either (die . show) pure
        runActions actions
      loop = do
        eof <- isEOF
        if eof then dispatch Quit >> pure () else do
          line <- getLine
          if all isSpace line then loop else do
            keepGoing <- dispatch (parseInput line)
            if keepGoing then loop else pure ()
  _ <- dispatch Start
  loop
