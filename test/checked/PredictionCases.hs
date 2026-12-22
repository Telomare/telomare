module PredictionCases (cases) where

import Control.Monad
import Core.Library
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.List (isPrefixOf,isSuffixOf,sort)
import Surface.Compile (compileFile,cStep)
import System.Directory (listDirectory)

cases :: (String -> Term -> [Val] -> IO ()) -> IO ()
cases checkCase = do
  let input = Snd >>> Snd
  names <- sort . filter (\s -> take 1 s >= "a" && ".surface" `isSuffixOf` s) <$> listDirectory "test/cases"
  forM_ names $ \name -> do
    let file = "test/cases/" ++ name
        prefix = "-- input: "
    ls <- lines <$> readFile file
    unless (any ("-- expect-error: " `isPrefixOf`) ls) $ do
      term <- cStep <$> (compileFile file >>= either fail pure)
      inputs <- mapM (either fail pure . parseVal . drop (length prefix)) (filter (isPrefixOf prefix) ls)
      checkCase name term inputs
  let wide = [N (bit k+j-1) | k <- [63,64,127,128,256], j <- [0..2]]
      mixed = [listV [N 1,N 0,N 2],pairV (N 1) (N (bit 128)),zeroV]
  let ambiguous = [pairV (N 1) (N (bit 128)),pairV (N 2) (N (bit 64))]
  checkCase "project" input ambiguous
  checkCase "branch" (cond (input >>> Fst) Zero (Pair one input)) ambiguous
  checkCase "wide" (Pair input input) (wide ++ mixed)
  checkCase "split" input wide
  checkCase "carry" (Pair Zero input) wide
  checkCase "share" (Pair (Pair input input) input) mixed
  checkCase "nested" (Pair Zero (input >>> Repeat (go (Pair one Id >>> Repeat (go suc)))))
    [pairV (N k) (N 3) | k <- [0..5]]
  forM_ allPrims $ \p -> checkCase (show p) (Pair Zero (input >>> primTerm p))
    [pairV a b | a <- mixed ++ [N (bit 127)], b <- [zeroV,N 3]]
