{-# LANGUAGE OverloadedStrings #-}
module StoreHost (testCommand, reportCache) where

import Control.Monad (forM, join, when)
import System.Exit (die,exitFailure)

import Store.Artifact
import Runtime.Value (Val(..),zeroV)
import Options (Program(..), testOptions)
import Runtime.Image (snapshot, evaluate)
import Telomare (CacheStats(..), Settings(..), testFile)

reportCache :: (String -> IO ()) -> String -> CacheStats -> IO ()
reportCache write label stats = do
  write ("store: " ++ label ++ if cacheHit stats then " [cached]" else " [miss]")
  let report kind action checked reused = when (checked + reused > 0) $
        write ("store: " ++ kind ++ " " ++ show checked ++ " " ++ action ++ ", " ++ show reused ++ " reused")
  report "modules" "inferred" (modulesInferred stats) (modulesReused stats)
  report "module proofs" "verified" (modulesVerified stats) (verificationsReused stats)
  report "specializations" "built" (specializationsBuilt stats) (specializationsReused stats)
  report "proofs" "checked" (proofsChecked stats) (proofsReused stats)
  report "native bodies" "lowered" (bodiesLowered stats) (bodiesReused stats)
  report "native routines" "emitted" (routinesEmitted stats) (routinesReused stats)

testCommand :: [String] -> IO ()
testCommand args = do
  Program file choice <- either die pure (testOptions args)
  let cache = store choice
      using action = maybe (pure Nothing) (fmap Just . action) cache
  (tests,stats,compiled) <- testFile choice file >>= either die pure
  _ <- using (\_ -> reportCache putStrLn "tests" stats)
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
