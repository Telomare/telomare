-- Read the programs in test/cases and what each one must do.
module Fixtures (Fixture(..), loadFixtures) where

import Control.Monad (forM)
import Data.Char (isLower)
import Data.List (stripPrefix)
import Text.Read (readMaybe)

import SourceBundle (readSources)

-- A diagnostic number, or the output for each input in turn.
data Fixture = Fixture String (Either Int [(String,String)])

-- Keep capitalized siblings available for imports without running them.
loadFixtures :: [String] -> IO ([(String,String)], [Fixture])
loadFixtures requested = do
  files <- readSources "test/cases"
  let cases = [(name,src) | (name@(c:_),src) <- files, isLower c]
  fixtures <- forM (if null requested then map fst cases else requested) $ \name -> do
    src <- maybe (fail ("unknown case " ++ name)) pure (lookup name cases)
    let directive prefix = [s | line <- lines src, Just s <- [stripPrefix prefix line]]
    case (map readMaybe (directive "-- expect-error: "), directive "-- input: ", directive "-- output: ") of
      ([Just tag],[],[]) -> pure (Fixture name (Left tag))
      ([],inputs@(_:_),outputs) | length inputs == length outputs -> pure (Fixture name (Right (zip inputs outputs)))
      _ -> fail (name ++ ": expected one diagnostic number or a nonempty stream of input/output pairs")
  pure (files,fixtures)
