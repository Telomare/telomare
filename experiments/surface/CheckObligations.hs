-- Regression checks for surface-obligations.md. Every proof is now
-- checked by the ordinary compiler. This driver supplies no proof rules.
module Main where

import Control.Monad (forM_, unless)
import Core.Eval (evalWith)
import Core.Value
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import Surface.Compile
import Surface.Parser (parseTyped)
import Surface.Prelude (bundledSources)

main :: IO ()
main = do
  let path name = "experiments/surface/obligations/" ++ name ++ ".surface"
      reject label why attempt = case attempt of
        Left err | why `isInfixOf` err -> putStrLn (label ++ " rejected")
                 | otherwise -> fail (label ++ ": " ++ err)
        Right _ -> fail (label ++ " unexpectedly passed")
  program <- compileFile (path "Run") >>= either fail pure
  forM_ [0..7] $ \n -> do
    let input = pairV zeroV (pairV zeroV (natV n))
        answer = foldr1 pairV (map natV [n+1,min n 2,if odd n then 1 else 0,max n 2])
    unless (evalWith True (cStep program) input == pairV zeroV answer) (fail "linked result")
  putStrLn "Nested maps and ordered selections passed eight inputs"
  forM_ ["BadTrees","BadInherited"] $ \label ->
    checkFile (path label) >>= reject label ".identity"
  libs <- either fail pure (M.fromList <$> mapM (\(n,s) -> (,) n <$> parseTyped n s) bundledSources)
  let test label why src = reject label why $ do
        m <- parseTyped "Trial" src
        fromSources (M.insert "Trial" m libs) "Trial"
      order s = "import Order\nimplementation trial :: TotalOrder Nat where\n  le x y = " ++ s
  test "uncertified argument" "cannot unify" "import Order\nwrong = least (<) 1 2"
  test "partial order" "trial.total" (order "x == y")
  test "preorder" "trial.antisymmetric" (order "x % 2 <= y % 2")
  test "nontransitive order" "trial.transitive" (order
    "x == y || (x == 0 && y == 1) || (x == 1 && y > 1) || (x > 1 && y == 0) || (x > 1 && y > 1 && x <= y)")
  test "mixed witnesses" "cannot prove mapping equation"
    "import Functional\nlaw mixed m n p xs = fmap m p xs === fmap n p xs"
  test "left projection" "cannot prove equation" (unlines
    ["import Order","choose :: TotalOrder a -> a -> a -> a","choose m x y = x",
     "law symmetric m x y = choose m x y === choose m y x"])
