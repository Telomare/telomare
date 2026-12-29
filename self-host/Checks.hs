-- Independent checks with names, so that a run can select some of them,
-- use every core and report all failures instead of just the first.
module Checks (Checks, check, section, runChecks) where

import Control.Concurrent (forkIO, getNumCapabilities)
import Control.Concurrent.MVar
import Control.Exception (SomeException, displayException, try)
import Control.Monad (replicateM, unless)
import Control.Monad.Writer (Writer, censor, execWriter, tell)
import Data.List (isInfixOf)
import qualified Data.Map as M
import GHC.Clock (getMonotonicTime)
import Numeric (showFFloat)
import System.Exit (exitFailure)

type Checks = Writer [(String,IO ())]

-- Each action must set up everything it needs. Only pure definitions can
-- be shared between checks.
check :: String -> IO () -> Checks ()
check name action = tell [(name,action)]

section :: String -> Checks () -> Checks ()
section prefix = censor (map (\(name,action) -> (prefix ++ "/" ++ name,action)))

-- Run the checks whose names contain one of the patterns, or all of them
-- given no patterns. Use +RTS -N1 to run them in order.
runChecks :: [String] -> Checks () -> IO ()
runChecks patterns checks = do
  let available = execWriter checks
      repeated = M.keys (M.filter (> (1 :: Int)) (M.fromListWith (+) [(name,1) | (name,_) <- available]))
      selected = [c | c@(name,_) <- available, null patterns || any (`isInfixOf` name) patterns]
      unmatched = [p | p <- patterns, not (any (isInfixOf p . fst) available)]
  unless (null repeated) (fail ("repeated check names " ++ show repeated))
  unless (null unmatched) (fail ("no check matches " ++ show unmatched))
  queue <- newMVar selected
  output <- newMVar ()
  failed <- newMVar []
  let next = modifyMVar queue $ \pending -> pure $ case pending of
        [] -> ([],Nothing)
        c:cs -> (cs,Just c)
      work = next >>= mapM_ (\(name,action) -> do
        start <- getMonotonicTime
        result <- try action
        end <- getMonotonicTime
        withMVar output $ \_ -> putStrLn (either (const "FAIL ") (const "ok   ") result ++
          showFFloat (Just 1) (end-start) "s " ++ name)
        case result of
          Left err -> modifyMVar_ failed (pure . ((name,displayException (err :: SomeException)):))
          Right () -> pure ()
        work)
  workers <- getNumCapabilities
  finished <- replicateM workers $ do
    done <- newEmptyMVar
    _ <- forkIO (work >> putMVar done ())
    pure done
  mapM_ takeMVar finished
  failures <- readMVar failed
  mapM_ (\(name,reason) -> putStrLn ("\n== " ++ name ++ "\n" ++ reason)) (reverse failures)
  putStrLn (show (length selected - length failures) ++ " of " ++ show (length selected) ++ " checks passed")
  unless (null failures) exitFailure
