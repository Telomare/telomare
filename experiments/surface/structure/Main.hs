-- Only clients see the declaration and the libraries together.
module Main where

import Compare
import Control.Monad (forM_, unless)
import Refinement (checkRefinement)
import Render
import Trees

showTree :: (a -> String) -> Tree a -> String
showTree label = foldTree (render (treeLayer rendering (Render label) (Render id)))

equalTree :: (a -> a -> Bool) -> Tree a -> Tree a -> Bool
equalTree eq = compareWith foldTree (treeLayer counting ignoreField childCount)
                           unroll (treeLayer matching (fieldBy eq) enqueue)

-- Independent expectations for the bounded test.
grow :: [Tree Int] -> [Tree Int]
grow ts = Leaf : [Node l x r | l <- ts, x <- [0..2], r <- ts]

expected :: (a -> String) -> Tree a -> String
expected _ Leaf = "Leaf()"
expected f (Node l x r) =
  "Node(" ++ expected f l ++ ", " ++ f x ++ ", " ++ expected f r ++ ")"

parity :: Tree Int -> Tree Int
parity Leaf = Leaf
parity (Node l x r) = Node (parity l) (x `mod` 2) (parity r)

main :: IO ()
main = do
  let trees = grow (grow [Leaf])
      sameParity x y = even x == even y
  checkRefinement trees
  forM_ trees $ \t ->
    forM_ [show, const "_"] $ \f ->
      unless (showTree f t == expected f t) (fail ("render " ++ show t))
  let pairs = [(x,y) | x <- trees, y <- trees]
  forM_ pairs $ \(x,y) ->
    unless (equalTree (==) x y == (x == y) &&
            equalTree sameParity x y == (parity x == parity y))
      (fail ("equality " ++ show (x,y)))
  -- After folding to String, the field and both children have the same type.
  let t = Node Leaf "secret" Leaf
  unless (showTree (const "_") t == "Node(Leaf(), _, Leaf())")
    (fail "mixed up the field and folded children")
  putStrLn (showTree (const "_") t)
  putStrLn (show (length trees) ++ " trees and " ++ show (length pairs) ++ " ordered pairs passed")
