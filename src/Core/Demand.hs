{-# LANGUAGE PatternSynonyms #-}
module Core.Demand
  ( Mask(Leaf,Fork), codeMask, planMask
  , Plan(..), inferGroup
  ) where

import Control.Monad (foldM)
import Control.Monad.Trans.Maybe (MaybeT(..))
import Data.Functor.Identity (runIdentity)
import Data.Maybe (listToMaybe)
import qualified Data.Set as Set
import Core.Dag (memoContexts)
import Core.Library (Code(..), CodeF(..), CodePlan, Prim(..), allPrims,
                     compile, indexCode, planId, planOp, primTerm)

-- A leaf retains a single cap. A fork additionally describes both fields.
-- Cache the number of field splits so even an intermediate demand can
-- be checked in constant time, before passing it further backwards.
data Mask = Leaf | Branch !Int !Mask !Mask deriving (Eq, Ord, Show)

pattern Fork :: Mask -> Mask -> Mask
pattern Fork a b <- Branch _ a b where
  Fork a b = Branch (1 + splits a + splits b) a b
{-# COMPLETE Leaf, Fork #-}

splits :: Mask -> Int
splits Leaf = 0
splits (Branch n _ _) = n

-- B.6 permits a finite cutoff. A small input mask can grow exponentially
-- inside a sequence even if its final demand would be small.
fork :: Mask -> Mask -> Maybe Mask
fork a b
  | splits a + splits b >= 4096 = Nothing
  | otherwise = Just (Fork a b)

merge :: Mask -> Mask -> Maybe Mask
merge Leaf b = Just b
merge a Leaf = Just a
merge (Fork a b) (Fork c d) = do
  l <- merge a c
  r <- merge b d
  fork l r

-- Each defining term has its own ID space. Cache the primitive's answer
-- in the caller, but traverse its definition with a separate table.
library :: [CodePlan]
library = map (indexCode . compile False . primTerm) allPrims

-- Both the instruction and the complete output shape determine demand.
-- Cache failed pulls too, keeping the original short circuit on overflow.
pull :: Monad m => (CodePlan -> Mask -> m (Maybe Mask))
     -> CodePlan -> Mask -> m (Maybe Mask)
pull query plan out = runMaybeT $ case planOp plan of
  Constant -> pure Leaf
  First -> bounded (fork out Leaf)
  Second -> bounded (fork Leaf out)
  Sequence cs -> foldM (flip go) out (reverse cs)
  Primitive p -> bounded $ runIdentity $
    memoContexts planId pull (\visit -> visit (library !! fromEnum p) out)
  Both f g -> do
    let (l,r) = case out of
          Leaf -> (Leaf,Leaf)
          Fork a b -> (a,b)
    a <- go f l
    b <- go g r
    bounded (merge a b)
  -- Include zero and one trip for nested loops. This covers derived
  -- conditionals exactly. Longer loops use their own back-edge masks.
  Trip h -> do
    more <- bounded (fork Leaf out) >>= go h
    bounded (merge out more >>= fork Leaf)
  where
    bounded = MaybeT . pure
    go i m = MaybeT (query i m)

codeMask :: Code -> Mask
codeMask = planMask . indexCode

-- | Reuse the instruction IDs allocated during predictor translation.
-- All refinements of this loop share one table.
planMask :: CodePlan -> Mask
planMask h = Fork Leaf (runIdentity (memoContexts planId pull stateMask))
  where
    -- The body returns (flag, next state). The loop input is (fuel, state).
    step query m = case fork Leaf m of
      Nothing -> pure Nothing
      Just out -> query h out
    -- Retain the last complete refinement, or aggregate caps if even
    -- direct demand is too large. Merge only adds splits, so an unchanged
    -- count is a fixed point. Allow twice the direct number of splits.
    stateMask query = do
      initial <- step query Leaf
      case initial of
        Nothing -> pure Leaf
        Just direct -> grow query (2 * splits direct) direct
    grow query budget m = do
      result <- step query m
      case result >>= merge m of
        Just next | splits next > splits m && splits next <= budget -> grow query budget next
        _ -> pure m

-- One loop-invariant element budget shared between source and destination.
-- Finite may-origins. New means "possibly outside the initial group".
-- It never stands for one allocation shared by successive iterations.
data Origin = Whole Int | Elements Int | New deriving (Eq,Ord,Show)
type Origins = Set.Set Origin
data Facts = Facts { allCells :: Origins, elementCells :: Origins,
                     fields :: Maybe (Facts,Facts), knownZero :: Maybe Bool } deriving Eq

unknownShape :: Origins -> Facts
unknownShape s = Facts s s Nothing Nothing

freshOrigin :: Origins
freshOrigin = Set.singleton New

-- An arbitrary head is covered by the element union. A tail keeps a
-- subset of that union, but a numeral split can change its root identity.
first, second :: Facts -> Facts
first (Facts _ _ (Just (l,_)) _) = l
first x = unknownShape (elementCells x)
second (Facts _ _ (Just (l,r)) _)
  | knownZero l == Just False = r
  | otherwise = r {allCells = Set.insert New (allCells r)}
second x = Facts (Set.insert New (allCells x)) (elementCells x) Nothing Nothing

assembled :: Facts -> Facts -> Facts
assembled a b = Facts (Set.unions [freshOrigin,allCells a,allCells b])
                      (Set.union (allCells a) (elementCells b)) (Just (a,b)) (Just False)

-- Join keeps the common prefix. No iteration can lengthen that prefix.
joinFacts :: Facts -> Facts -> Facts
joinFacts x y = Facts (Set.union (allCells x) (allCells y))
                      (Set.union (elementCells x) (elementCells y)) common shape
  where
    shape = if knownZero x == knownZero y then knownZero x else Nothing
    common = case (fields x,fields y) of
      (Just (a,b),Just (c,d)) -> Just (joinFacts a c,joinFacts b d)
      _ -> Nothing

zero :: Facts
zero = (unknownShape Set.empty) {knownZero = Just True}

-- A positive numeral may be a new root. Every logical head is zero.
number :: Facts
number = Facts freshOrigin Set.empty Nothing Nothing

transfer :: Prim -> Facts -> Facts
transfer op x = case op of
  PAdd -> spine
  PMonus -> spine
  PMul -> number
  PLt -> number
  PEq -> number
  PDivmod | noDrop -> assembled zero a
          | otherwise -> assembled number spine
  where
    a = first x
    noDrop = knownZero (second x) == Just True
    -- add prepends only zeros. monus removes a prefix. Both can change
    -- root identity. divmod's remainder can also reuse a unchanged.
    spine | noDrop = a
          | otherwise = Facts (Set.insert New (allCells a)) (elementCells a) Nothing Nothing

-- Both models follow the selected instructions. Reference code has no
-- KPrim nodes.
origins :: Code -> Facts -> Facts
origins = go
  where
    go KZero _ = zero
    go KFst x = first x
    go KSnd x = second x
    go (KPair a b) x = assembled (go a x) (go b x)
    go (KPrim op) x = transfer op x
    go (KSeq cs) x = sequenceFacts cs x
    -- A syntactically zero flag permits at most one body run.
    go (KRepeat h@(KPair KZero _)) x = case knownZero (first x) of
      Just True -> s
      Just False -> step
      Nothing -> joinFacts s step
      where s = second x
            step = second (go h s)
    go (KRepeat h) x = result {allCells = Set.insert New (allCells result)}
      where
        -- Include zero trips and early exits. Exhaustion may repack a
        -- numeral and change its root identity.
        result = close (second x)
        close s = let next = joinFacts s (second (go h s))
                  in if s == next then s else close next
    sequenceFacts [] x = x
    -- Keep conditional alternatives apart until the next test consumes
    -- the flag. Even skipped group candidates participate in this flow.
    sequenceFacts (KRepeat h@(KPair KZero _):test@(KRepeat (KPair KZero _)):rest) x =
      let s = second x in sequenceFacts rest (joinFacts (go test s) (go test (second (go h s))))
    sequenceFacts (c:cs) x = sequenceFacts cs (go c x)

-- Candidates are right-associated tuples of lists. A field whose whole
-- storage is needed must remain in the invariant on the next iteration.
-- In particular, this recovers the stable-source case automatically.
data Plan = Plan Int (Set.Set Int) deriving (Eq,Show)

proveGroup :: (Facts -> Facts) -> Int -> Maybe Plan
proveGroup body arity = close Set.empty
  where
    field i = Facts (Set.singleton (Whole i)) (Set.singleton (Elements i)) Nothing Nothing
    -- Fields describe projections even if the caller supplies zero.
    seed = foldr1 (\a b -> (assembled a b) { knownZero = Nothing }) (map field [1..arity])
    split 1 x = [x]
    split n x = first x : split (n-1) (second x)
    result = split arity (second (body seed))
    close pinned =
      let used = Set.unions [if Set.member i pinned then allCells r else elementCells r
                            | (i,r) <- zip [1..] result]
          next = Set.union pinned (Set.fromList [i | Whole i <- Set.toList used])
      in if Set.member New used then Nothing
         else if next == pinned then Just (Plan arity pinned) else close next

-- A one-shot repeat can benefit from a tighter peak but has no recurring
-- savings. Avoid reanalyzing entire nested conditionals for each arm.
-- Only skip the candidate at its entry point. An enclosing proof must
-- still account for every instruction on both paths.
inferGroup :: Bool -> Code -> Maybe Plan
inferGroup digits h@(KPair KZero _)
  | digits || remaining 4096 h == 0 = Nothing
inferGroup _ h = listToMaybe [p | n <- [2..4], Just p <- [proveGroup body n]]
  where body = origins h

remaining :: Int -> Code -> Int
remaining 0 _ = 0
remaining n (KPair a b) = remaining (remaining (n-1) a) b
remaining n (KSeq cs) = walk (n-1) cs
  where
    walk 0 _ = 0
    walk k [] = k
    walk k (c:rest) = walk (remaining k c) rest
remaining n (KRepeat h) = remaining (n-1) h
remaining n _ = n-1
