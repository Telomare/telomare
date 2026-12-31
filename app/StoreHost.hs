{-# LANGUAGE OverloadedStrings #-}
module StoreHost (testCommand, reportCache) where

import Control.Monad (forM, join, when)
import System.Exit (die,exitFailure)

import Store.Artifact
import Runtime.Value (Val(..),zeroV)
import Options (Program(..), testOptions)
import Runtime.Image (snapshot, evaluate)
import Telomare (Settings(..), testFile)

reportCache :: (String -> IO ()) -> String -> Bool -> IO ()
reportCache write label hit = write ("store: " ++ label ++ if hit then " [cached]" else " [miss]")

testCommand :: [String] -> IO ()
testCommand args = do
  Program file choice <- either die pure (testOptions args)
  let cache = store choice
      using action = maybe (pure Nothing) (fmap Just . action) cache
  (tests,hit,compiled) <- testFile choice file >>= either die pure
  _ <- using (\_ -> reportCache putStrLn "tests" hit)
  let reused = length tests - compiled
  _ <- using (\_ -> putStrLn ("store: " ++ show compiled ++ " compiled, " ++
                        show reused ++ (if reused == 1 then " image reused" else " images reused")))
  results <- forM tests $ \(name,term) -> do
    let image = snapshot term
        result = artifactKey ("test/3/image/zero/bool/" <> image) []
    stored <- join <$> using (`loadArtifact` result)
    (passed,hit) <- case stored of
      Just "true" -> pure (True,True)
      Just "false" -> pure (False,True)
      _ -> do
        ok <- case evaluate term zeroV of
          N 1 -> pure True
          N 0 -> pure False
          _ -> die (name ++ " returned an invalid Boolean")
        _ <- using (\dir -> storeArtifact dir result (if ok then "true" else "false"))
        pure (ok,False)
    putStrLn ((if passed then "PASS " else "FAIL ") ++ name ++
              (if hit then " [cached] " else " [ran] ") ++ show result)
    pure (passed,hit)
  let hits = length (filter snd results)
      failures = length (filter (not . fst) results)
  putStrLn (show (length tests - hits) ++ " ran, " ++ show hits ++ " cached, " ++ show failures ++ " failed")
  when (failures /= 0) exitFailure
