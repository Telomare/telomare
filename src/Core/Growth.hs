-- | Upper bounds on logical pair counts, independent of physical sharing.
-- A mask assigns a multiplicity to each position in the expanded input tree.
module Core.Growth
  ( Mask, none, subtree, together, alternative, maxWeight
  , Growth(..), analyze, nodeBound, successorBound
  ) where

import Core.Term
import Core.Value (Val, isZero, fstV, sndV, nodeCount)
import Numeric.Natural (Natural)

data Mask = Uniform !Natural | Split !Natural Mask Mask
  deriving (Eq, Show)

none :: Mask
none = Uniform 0

-- False means left. Cover the entire subtree, including its root position.
subtree :: [Bool] -> Mask
subtree = foldr project (Uniform 1)

project :: Bool -> Mask -> Mask
project _ (Uniform 0) = none
project False m = Split 0 m none
project True m = Split 0 none m

parts :: Mask -> (Natural, Mask, Mask)
parts m@(Uniform k) = (k,m,m)
parts (Split k a b) = (k,a,b)

split :: Natural -> Mask -> Mask -> Mask
split k (Uniform a) (Uniform b) | k == a && k == b = Uniform k
split k a b = Split k a b

-- Sequential uses add. Mutually exclusive alternatives take pointwise maxima.
together, alternative :: Mask -> Mask -> Mask
together = merge (+)
alternative = merge max

merge :: (Natural -> Natural -> Natural) -> Mask -> Mask -> Mask
merge _ (Uniform 0) b = b
merge _ a (Uniform 0) = a
merge op (Uniform a) (Uniform b) = Uniform (op a b)
merge op a b = split (op k j) (merge op l x) (merge op r y)
  where
    (k,l,r) = parts a
    (j,x,y) = parts b

maxWeight :: Mask -> Natural
maxWeight (Uniform k) = k
maxWeight (Split k a b) = max k (max (maxWeight a) (maxWeight b))

data Growth = Growth { weights :: Mask, gain :: Natural }
  deriving (Eq, Show)

-- | Evaluate a certificate against a particular logical input.
nodeBound :: Growth -> Val -> Natural
nodeBound (Growth m g) v = g + count m v
  where
    count (Uniform k) x = k * nodeCount x
    count (Split k l r) x
      | isZero x = 0
      | otherwise = k + count l (fstV x) + count r (sndV x)

-- | Nothing means no linear certificate was found. Pull output weights
-- backwards so that composition can discard unused or duplicated fields.
analyze :: Term -> Maybe Growth
analyze t = pull (canon t) (Uniform 1)

-- | Bound just the saved state on every annotated boundary with
-- |state| <= s and |input| <= i. Keep alternatives at the result
-- separate: a choice of state or input needs max s i, not s+i.
successorBound :: Natural -> Natural -> Term -> Maybe Natural
successorBound s i t = bound (canon t) (subtree [False])
  where
    bound _ (Uniform 0) = Just 0
    bound (IfZero _ a b) m = max <$> bound a m <*> bound b m
    bound (Pair a b) m =
      let (k,l,r) = parts m
      in (\x y -> k+x+y) <$> bound a l <*> bound b r
    bound term m = do
      Growth w g <- pull term m
      -- The boundary has three enclosing pairs. Its two halves
      -- (sizes and data) have the same logical component bounds.
      let (k,sizes,values) = parts w
          half mask = let (j,a,b) = parts mask
                      in j + maxWeight a * s + maxWeight b * i
      pure (g + k + half sizes + half values)

pull :: Term -> Mask -> Maybe Growth
pull _ (Uniform 0) = Just (Growth none 0)
pull Id m = Just (Growth m 0)
pull Zero _ = Just (Growth none 0)
pull Fst m = Just (Growth (project False m) 0)
pull Snd m = Just (Growth (project True m) 0)
pull (Pair a b) m = do
  let (k,l,r) = parts m
  Growth x g <- pull a l
  Growth y h <- pull b r
  pure (Growth (together x y) (k + g + h))
pull (IfZero _ a b) m = do
  Growth x g <- pull a m
  Growth y h <- pull b m
  pure (Growth (alternative x y) (max g h))
pull (Repeat h) m = loop h (subtree [True]) m
pull (Iter h) m = loop h (Uniform 1) m
pull t@Comp{} m = foldr step (Just (Growth m 0)) (chain t)
  where
    step f rest = do
      Growth out g <- rest
      Growth input h <- pull f out
      pure (Growth input (g + h))

-- A step with maximum weight <= 1 grows the state by at most g.
-- Trips <= spine length <= logical size of the fuel. Include the seed
-- even for zero trips. Repeat only carries the body's second projection.
loop :: Term -> Mask -> Mask -> Maybe Growth
loop h payload out = do
  Growth m g <- pull h payload
  let k = maxWeight out
  if maxWeight m <= 1
    then pure (Growth (Split 0 (Uniform (k*g)) (Uniform k)) 0)
    else Nothing
