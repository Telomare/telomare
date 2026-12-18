-- | Upper bounds on logical pair counts, independent of physical sharing.
-- A mask assigns a multiplicity to each position in the expanded input tree.
module Core.Growth
  ( Mask, none, subtree, together, alternative, maxWeight
  , Growth(..), analyze, nodeBound, successorBound
  ) where

import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Maybe (MaybeT(..))
import Data.Functor.Identity (runIdentity)
import qualified Data.IntMap as IM
import qualified Core.Dag as D
import Core.Syntax (Term, Node(..), Factor(..), splitComp, PathStep(..), simplePath)
import Core.Value (Val, isZero, fstV, sndV, nodeCount)
import Numeric.Natural (Natural)

-- The same projection can be queried at every depth of a long chain.
-- Compare cached depths before descending into the full mask. Leave the
-- depth lazy so building a key doesn't force unused subtrees.
data Mask = Uniform !Natural | Split !Natural Int Mask Mask
  deriving (Eq, Ord)

instance Show Mask where
  showsPrec p m = showParen (p > 10) $ case m of
    Uniform k -> showString "Uniform " . shows k
    Split k _ l r -> showString "Split " . shows k . showChar ' '
      . showsPrec 11 l . showChar ' ' . showsPrec 11 r

branch :: Natural -> Mask -> Mask -> Mask
branch k a b = Split k (1 + max (depth a) (depth b)) a b
  where
    depth (Uniform _) = 0
    depth (Split _ d _ _) = d

none :: Mask
none = Uniform 0

-- False means left. Cover the entire subtree, including its root position.
subtree :: [Bool] -> Mask
subtree = foldr project (Uniform 1)

project :: Bool -> Mask -> Mask
project _ (Uniform 0) = none
project False m = branch 0 m none
project True m = branch 0 none m

parts :: Mask -> (Natural, Mask, Mask)
parts m@(Uniform k) = (k,m,m)
parts (Split k _ a b) = (k,a,b)

split :: Natural -> Mask -> Mask -> Mask
split k (Uniform a) (Uniform b) | k == a && k == b = Uniform k
split k a b = branch k a b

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
maxWeight (Split k _ a b) = max k (max (maxWeight a) (maxWeight b))

data Growth = Growth { weights :: Mask, gain :: Natural }
  deriving (Eq, Show)

-- | Evaluate a certificate against a particular logical input.
nodeBound :: Growth -> Val -> Natural
nodeBound (Growth m g) v = g + count m v
  where
    count (Uniform k) x = k * nodeCount x
    count (Split k _ l r) x
      | isZero x = 0
      | otherwise = k + count l (fstV x) + count r (sndV x)

-- | Nothing means no linear certificate was found. Pull output weights
-- backwards so that composition can discard unused or duplicated fields.
analyze :: Term -> Maybe Growth
analyze t = case simplePath t of
  Just steps -> Just (Growth (pathWeights steps (Uniform 1)) 0)
  Nothing -> runIdentity $ D.memoWhen (composite at) id (pull at) (\go -> go root (Uniform 1))
  where
    D.Graph root dag = D.canonical t
    at = (D.dNodes dag IM.!)

-- A path only selects existing fields. No step adds to the gain.
pathWeights :: [PathStep] -> Mask -> Mask
pathWeights steps out = foldr step out steps
  where
    step TakeLeft = project False
    step TakeRight = project True
    step Clear = const none

composite :: (Int -> Node Int) -> Int -> Bool
composite at i = case at i of
  NPair{} -> True
  NComp{} -> True
  NIter{} -> True
  _ -> False

-- | Bound just the saved state on every annotated boundary with
-- |state| <= s and |input| <= i. Keep alternatives at the result
-- separate: a choice of state or input needs max s i, not s+i.
successorBound :: Natural -> Natural -> Term -> Maybe Natural
successorBound s i t = case simplePath t of
  Just steps -> Just (price (Growth (pathWeights steps out) 0))
  Nothing -> runIdentity $ D.memoWhen (composite at) id (pull at) $ \growth ->
    D.memoWhen (composite at) id (bound growth) (\go -> go root out)
  where
    out = subtree [False]
    D.Graph root dag = D.canonical t
    at = (D.dNodes dag IM.!)

    -- Result branches have scalar bounds. All other nodes consult the
    -- same table of growth certificates, even across different branches.
    bound _ _ _ (Uniform 0) = pure (Just 0)
    bound growth query node m = runMaybeT $ case at node of
      NComp a r | (Branch _ f g, Nothing) <- splitComp at a r ->
        max <$> go f m <*> go g m
      NPair a b ->
        let (k,l,r) = parts m
        in (\x y -> k+x+y) <$> go a l <*> go b r
      _ -> price <$> MaybeT (lift (growth node m))
      where go j mask = MaybeT (query j mask)

    -- The boundary has three enclosing pairs. Its two halves
    -- (sizes and data) have the same logical component bounds.
    price (Growth w g) = g + k + half sizes + half values
      where
        (k,sizes,values) = parts w
        half mask = let (j,a,b) = parts mask
                    in j + maxWeight a * s + maxWeight b * i

pull :: Monad m => (Int -> Node Int) -> (Int -> Mask -> m (Maybe Growth))
     -> Int -> Mask -> m (Maybe Growth)
pull _ _ _ (Uniform 0) = pure (Just (Growth none 0))
pull at query node out = runMaybeT $ case at node of
  NId -> pure (Growth out 0)
  NZero -> pure (Growth none 0)
  NFst -> pure (Growth (project False out) 0)
  NSnd -> pure (Growth (project True out) 0)
  NPair a b -> do
    let (k,l,r) = parts out
    Growth x g <- go a l
    Growth y h <- go b r
    pure (Growth (together x y) (k + g + h))
  NIter h -> loop h (Uniform 1) out
  NComp a r -> case splitComp at a r of
    (part,Nothing) -> step part out
    (part,Just rest) -> do
      Growth m g <- go rest out
      Growth input h <- step part m
      pure (Growth input (g+h))
  where
    go j m = MaybeT (query j m)
    step _ (Uniform 0) = pure (Growth none 0)
    step (Plain j) m = go j m
    step (Branch _ a b) m = do
      Growth x g <- go a m
      Growth y h <- go b m
      pure (Growth (alternative x y) (max g h))
    step (Loop h) m = loop h (subtree [True]) m

    -- A step with maximum weight <= 1 grows the state by at most g.
    -- Trips <= spine length <= logical size of the fuel. Include the seed
    -- even for zero trips. Repeat only carries the body's second projection.
    loop h payload m = do
      Growth w g <- go h payload
      let k = maxWeight m
      if maxWeight w <= 1
        then pure (Growth (branch 0 (Uniform (k*g)) (Uniform k)) 0)
        else MaybeT (pure Nothing)
