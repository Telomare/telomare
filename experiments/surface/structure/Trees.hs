-- A declaration depends only on the shared signature.
module Trees (Tree(..), Layer, treeLayer, unroll, foldTree) where

import Structure

data Tree a = Leaf | Node (Tree a) a (Tree a) deriving (Eq, Show)
type Layer a r = Either () (r,(a,r))

-- One open expression, including the two constructor names.
treeLayer :: Algebra k -> k a -> k r -> k (Layer a r)
treeLayer h field child =
  choice h (named h "Leaf" (unit h))
           (named h "Node" (both h child (both h field child)))

unroll :: Tree a -> Layer a (Tree a)
unroll Leaf = Left ()
unroll (Node l x r) = Right (l,(x,r))

foldTree :: (Layer a b -> b) -> Tree a -> b
foldTree step = go
  where
    go Leaf = step (Left ())
    go (Node l x r) = step (Right (go l,(x,go r)))
