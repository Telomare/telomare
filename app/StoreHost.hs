{-# LANGUAGE OverloadedStrings #-}
module StoreHost (storeCommand, showCommand, testCommand) where

import Control.Monad (forM, when)
import System.Exit (die,exitFailure)

import Core.Content
import Core.Eval (evalWith)
import Core.Term (Term)
import Core.Text (printTerm)
import Core.Value (Val(..),zeroV)
import Options (storeOptions)
import Surface.Compile (compileTestsWith)

storeCommand :: (FilePath -> IO Term) -> [String] -> IO ()
storeCommand load args = do
  (file,dir,_) <- either die pure (storeOptions False args)
  load file >>= storeTerm dir >>= print

showCommand :: [String] -> IO ()
showCommand args = do
  (text,dir,_) <- either die pure (storeOptions False args)
  key <- maybe (die "expected a 64-character lowercase SHA-256 ID") pure (parseDigest text)
  found <- loadTerm dir key
  maybe (die "missing or corrupt Core term") (putStr . printTerm "term") found

testCommand :: [String] -> IO ()
testCommand args = do
  (file,dir,cache) <- either die pure (storeOptions True args)
  (tests,notes) <- compileTestsWith (if cache then Just dir else Nothing) file >>= either die pure
  mapM_ (putStrLn . ("store: " ++)) notes
  results <- forM tests $ \(name,term) -> do
    key <- if cache then storeTerm dir term else pure (termId term)
    -- Bump the derivation version for changes to evaluation, the
    -- closed input or the meaning of a successful Boolean result.
    let result = artifactKey "test/1/digits/zero/bool" [key]
    stored <- if cache then loadArtifact dir result else pure Nothing
    (passed,hit) <- case stored of
      Just "true" -> pure (True,True)
      Just "false" -> pure (False,True)
      _ -> do
        ok <- case evalWith True term zeroV of
          N 1 -> pure True
          N 0 -> pure False
          _ -> die (name ++ " returned an invalid Boolean")
        when cache (storeArtifact dir result (if ok then "true" else "false"))
        pure (ok,False)
    putStrLn ((if passed then "PASS " else "FAIL ") ++ name ++
              (if hit then " [cached] " else " [ran] ") ++ show key)
    pure (passed,hit)
  let hits = length (filter snd results)
      failures = length (filter (not . fst) results)
  putStrLn (show (length tests - hits) ++ " ran, " ++ show hits ++ " cached, " ++ show failures ++ " failed")
  when (failures /= 0) exitFailure
