module Refinement (checkRefinement) where

import Control.Monad (forM_, unless)
import Data.Coerce (coerce)
import Predicate
import Structure
import Trees

allTree :: (a -> Bool) -> Tree a -> Bool
allTree p = foldTree (holds (treeLayer universal (Predicate p) (Predicate id)))

-- Only this module can introduce Positive. The successful branch models
-- the erased change of domain. Its explicit guard is still a traversal.
newtype Positive = Positive Int

checkPositive :: Tree Int -> Maybe (Tree Positive)
checkPositive t
  | allTree (> 0) t = Just (coerce t)
  | otherwise = Nothing

quotients :: Int -> Tree Positive -> Tree Int
quotients n = foldTree step
  where
    step (Left ()) = Leaf
    step (Right (l,(Positive x,r))) = Node l (n `div` x) r

-- Independent reference checks each label before division.
reference :: Int -> Tree Int -> Maybe (Tree Int)
reference _ Leaf = Just Leaf
reference n (Node l x r)
  | x > 0 = Node <$> reference n l <*> pure (n `div` x) <*> reference n r
  | otherwise = Nothing

-- Test oracle only. Interpret the same description as a finite set of
-- layer values, each paired with membership in the intended subdomain.
newtype Cases a = Cases [(a,Bool)]

membership :: Algebra Cases
membership = Algebra
  { unit = Cases [((),True)]
  , both = \(Cases ps) (Cases qs) ->
      Cases [((x,y),p && q) | (x,p) <- ps, (y,q) <- qs]
  , choice = \(Cases ps) (Cases qs) ->
      Cases ([(Left x,p) | (x,p) <- ps] ++ [(Right y,q) | (y,q) <- qs])
  , named = const id
  }

checkLayer :: String -> Int -> Cases a -> Predicate a -> [Predicate a] -> IO ()
checkLayer label size (Cases rows) good bad = do
  let agrees p = all (\(x,ok) -> holds p x == ok) rows
  unless (length rows == size && agrees good && all (not . agrees) bad)
    (fail ("unexpected layer correspondence for " ++ label))

listLayer :: Algebra k -> k a -> k r -> k (Either () (a,r))
listLayer h field child = choice h (unit h) (both h field child)

checkRefinement :: [Tree Int] -> IO ()
checkRefinement trees = do
  let bit = Predicate id
      ignore = Predicate (const True)
      checked = Cases [(False,False),(True,True)]
      untouched = Cases [(False,True),(True,True)]
      pair h p q child = treeLayer h (both h p q) child
  checkLayer "list" 5 (listLayer membership checked checked)
    (listLayer universal bit bit) [listLayer universal bit ignore]
  checkLayer "tree" 9 (treeLayer membership checked checked)
    (treeLayer universal bit bit) [treeLayer universal ignore bit, treeLayer universal bit ignore]
  -- Distinct slots can have the same domain. Refining a repeated parameter
  -- instead requires evidence at both positions.
  checkLayer "first only" 17 (pair membership checked untouched checked)
    (pair universal bit ignore bit) [pair universal ignore bit bit, pair universal bit bit bit]
  checkLayer "repeated" 17 (pair membership checked checked checked)
    (pair universal bit bit bit) [pair universal bit ignore bit, pair universal ignore bit bit]
  forM_ trees $ \t ->
    unless (fmap (quotients 12) (checkPositive t) == reference 12 t)
      (fail ("unexpected refined view of " ++ show t))
  putStrLn "List, tree, mixed and repeated fields passed. Checked division on refined trees."
