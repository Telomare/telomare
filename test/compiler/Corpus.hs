-- | Small programs with the answer the checker must give, and inputs for
-- comparing accepted ones with the oracle. A line starting with === opens
-- each program.
--
-- > === accept      The program compiles and agrees with the oracle.
-- > === accept small   The same, but its cost explodes with the input.
-- > === reject 90   The program is wrong and gets this diagnostic.
-- > === gap 90      The program is right, but the checker cannot see why.
-- > === limit       The compiler gives up.
module Corpus (Entry(..), Verdict(..), loadCorpus, inputsFor, smallInputs) where

import Data.List (isPrefixOf, sort)
import System.Directory (listDirectory)
import System.FilePath ((</>))

import Runtime.Value

data Verdict = Accept | AcceptSmall | Reject Int | Gap Int | Limit deriving (Eq, Show)
data Entry = Entry { label :: String, verdict :: Verdict, source :: String }

loadCorpus :: IO [Entry]
loadCorpus = do
  files <- sort <$> listDirectory directory
  concat <$> mapM (\file -> readFile (directory </> file) >>= entries file . zip [1 :: Int ..] . lines) files
  where
    directory = "test/corpus"
    header (_,line) = "=== " `isPrefixOf` line
    entries file rows = case dropWhile (not . header) rows of
      [] -> pure []
      (n,line):rest -> do
        let (body,more) = break header rest
            name = file ++ ":" ++ show n
        v <- case words (drop 4 line) of
          ["accept"] -> pure Accept
          ["accept","small"] -> pure AcceptSmall
          ["reject",k] -> pure (Reject (read k))
          ["gap",k] -> pure (Gap (read k))
          ["limit"] -> pure Limit
          _ -> fail (name ++ " has an invalid verdict")
        (Entry name v (unlines (map snd body)) :) <$> entries file more

-- Numbers, lists, pairs and arbitrary trees, chosen by a fixed generator.
inputsFor :: Int -> String -> [Val]
inputsFor count seed = take count (go (fromIntegral (length seed)))
  where go g = let (v,g') = input g in v : go g'

smallInputs :: [Val]
smallInputs = [zeroV,N 1,N 2,listV [N 1,zeroV,N 2]]

type Gen = Integer

pick :: Int -> Gen -> (Int,Gen)
pick n s =
  let s' = (s * 6364136223846793005 + 1442695040888963407) `mod` (2 ^ (64 :: Int))
  in (fromIntegral ((s' `div` (2 ^ (33 :: Int))) `mod` fromIntegral n),s')

input :: Gen -> (Val,Gen)
input g0 = let (c,g) = pick 7 g0 in case c of
  0 -> small g
  1 -> list small g
  2 -> both small small g
  3 -> both small (list small) g
  4 -> list (both small (list small)) g
  5 -> both (tree 2) (tree 2) g
  _ -> tree 3 g
  where
    small g = let (k,g') = pick 12 g in (natV (fromIntegral k),g')
    both a b g = let (x,g') = a g; (y,g'') = b g' in (pairV x y,g'')
    list item g = let (n,g') = pick 6 g in several n g' []
      where several 0 q acc = (listV acc,q)
            several k q acc = let (v,q') = item q in several (k-1 :: Int) q' (v:acc)
    tree :: Int -> Gen -> (Val,Gen)
    tree 0 g = small g
    tree depth g = case pick 6 g of
      (0,g') -> (zeroV,g')
      (1,g') -> small g'
      (_,g') -> both (tree (depth-1)) (tree (depth-1)) g'
