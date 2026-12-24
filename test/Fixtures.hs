-- Both runners check the reference compiler against the source directives.
-- Native diagnostic tags and execution oracles belong to the runners.
module Fixtures (Fixture(..), Outcome(..), loadFixtures, compileFixture) where

import Control.Monad (forM)
import Data.Char (isLower, isSpace)
import Data.List (isInfixOf, stripPrefix)
import Data.List.NonEmpty (NonEmpty)
import qualified Data.List.NonEmpty as NE
import System.FilePath ((</>), (<.>))

import SourceBundle (readSources)
import Surface.Compile (Compiled, compileFile)

data Fixture = Fixture String String (Either String (NonEmpty (String,String)))
data Outcome = Rejection | Program Compiled (NonEmpty (String,String))

directory :: FilePath
directory = "test/cases"

-- Keep capitalized siblings available for imports without running them.
loadFixtures :: [String] -> IO ([(String,String)], [Fixture])
loadFixtures requested = do
  files <- readSources directory
  let cases = [(name,src) | (name@(c:_),src) <- files, isLower c]
  fixtures <- forM (if null requested then map fst cases else requested) $ \name -> do
    src <- maybe (fail ("unknown case " ++ name)) pure (lookup name cases)
    let directive prefix = [s | line <- lines src, Just s <- [stripPrefix prefix line]]
        inputs = directive "-- input: "
        outputs = directive "-- output: "
    case (directive "-- expect-error: ", inputs, outputs) of
      ([msg],[],[]) | any (not . isSpace) msg -> pure (Fixture name src (Left msg))
      ([],_,_) | length inputs == length outputs, Just steps <- NE.nonEmpty (zip inputs outputs) ->
        pure (Fixture name src (Right steps))
      _ -> fail (name ++ ": expected one error or a nonempty stream of input/output pairs")
  pure (files,fixtures)

compileFixture :: Fixture -> IO (Either String Outcome)
compileFixture (Fixture name _ expected) = do
  result <- compileFile (directory </> name <.> "tel")
  pure $ case (expected,result) of
    (Left msg,Left err) | msg `isInfixOf` err -> Right Rejection
                        | otherwise -> Left ("expected " ++ msg ++ ", got " ++ err)
    (Left msg,Right _) -> Left ("compiled, expected " ++ msg)
    (Right _,Left err) -> Left ("does not compile: " ++ err)
    (Right steps,Right c) -> Right (Program c steps)
