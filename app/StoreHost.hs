{-# LANGUAGE OverloadedStrings #-}
module StoreHost (testCommand, reportCache) where

import Control.Monad (forM, when)
import System.Exit (die,exitFailure)

import Store.Artifact
import Runtime.Value (Val(..),zeroV)
import Options (storeOptions)
import Runtime.Image (snapshot, evaluate)
import Telomare (CacheStats(..), testFileWithStats)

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
  (file,dir,cache) <- either die pure (storeOptions args)
  (tests,stats,compiled) <- testFileWithStats (if cache then Just dir else Nothing) file >>= either die pure
  when cache (reportCache putStrLn "tests" stats)
  let reused = length tests - compiled
  when cache (putStrLn ("store: " ++ show compiled ++ " compiled, " ++
                        show reused ++ (if reused == 1 then " image reused" else " images reused")))
  results <- forM tests $ \(name,term) -> do
    let image = snapshot term
        result = artifactKey ("test/3/image/zero/bool/" <> image) []
    stored <- if cache then loadArtifact dir result else pure Nothing
    (passed,hit) <- case stored of
      Just "true" -> pure (True,True)
      Just "false" -> pure (False,True)
      _ -> do
        ok <- case evaluate term zeroV of
          N 1 -> pure True
          N 0 -> pure False
          _ -> die (name ++ " returned an invalid Boolean")
        when cache (storeArtifact dir result (if ok then "true" else "false"))
        pure (ok,False)
    putStrLn ((if passed then "PASS " else "FAIL ") ++ name ++
              (if hit then " [cached] " else " [ran] ") ++ show result)
    pure (passed,hit)
  let hits = length (filter snd results)
      failures = length (filter (not . fst) results)
  putStrLn (show (length tests - hits) ++ " ran, " ++ show hits ++ " cached, " ++ show failures ++ " failed")
  when (failures /= 0) exitFailure
