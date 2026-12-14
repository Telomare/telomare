module Core.Demand
  ( Mask(..), slots, need, loopMask, codeMask
  , Plan(..), GroupPolicy(..), infer, inferWith
  ) where

import Data.Maybe (listToMaybe)
import qualified Data.Set as Set
import Core.Library (Code(..), Prim(..), compile, primTerm)
import Core.Term (Term)

-- A leaf retains a single cap. A fork additionally describes both fields.
data Mask = Leaf | Fork Mask Mask deriving (Eq, Show)

slots :: Mask -> Int
slots Leaf = 1
slots (Fork l r) = 1 + slots l + slots r

merge :: Mask -> Mask -> Mask
merge Leaf b = b
merge a Leaf = a
merge (Fork a b) (Fork c d) = Fork (merge a c) (merge b d)

-- Pull output demands back to the input. Even a leaf output needs the
-- projections used to calculate the term's own peak and root cap.
need :: Term -> Mask -> Mask
need = pullCode . compile False

pullCode :: Code -> Mask -> Mask
pullCode KZero _ = Leaf
pullCode KFst out = Fork out Leaf
pullCode KSnd out = Fork Leaf out
pullCode (KSeq cs) out = foldr pullCode out cs
pullCode (KPrim p) out = need (primTerm p) out
pullCode (KPair f g) out = merge (pullCode f l) (pullCode g r)
  where (l,r) = case out of
          Leaf -> (Leaf, Leaf)
          Fork a b -> (a,b)
-- Include zero and one trip for nested loops. This covers derived conditionals
-- exactly for control flow. Longer loops use their own back-edge masks.
pullCode (KRepeat h) out = Fork Leaf (merge out (pullCode h (Fork Leaf out)))

loopMask :: Term -> Mask
loopMask = codeMask . compile False

codeMask :: Code -> Mask
codeMask h = Fork Leaf (grow direct)
  where
    -- The body returns (flag, next state). The loop input is (fuel, state).
    pull m = pullCode h (Fork Leaf m)
    direct = pull Leaf
    -- Precision budget: allow twice the direct number of field splits.
    -- Each accepted change adds a split. Pure traversal cannot diverge here.
    budget = 2 * slots direct - 1
    grow m
      | next == m || slots next > budget = m
      | otherwise = grow next
      where next = merge m (pull m)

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

-- Off and Opaque are conservative controls for the inference experiments.
-- Transfer analyzes every body. Recurrent skips one-shot group candidates.
data GroupPolicy = Off | Opaque | Transfer | Recurrent deriving (Eq,Show)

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
-- KPrim nodes. An opaque operation can retain any input or add new cells.
origins :: GroupPolicy -> Code -> Facts -> Facts
origins policy = go
  where
    go KZero _ = zero
    go KFst x = first x
    go KSnd x = second x
    go (KPair a b) x = assembled (go a x) (go b x)
    go (KPrim op) x
      | policy == Opaque = unknownShape (Set.insert New (allCells x))
      | otherwise = transfer op x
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

-- Direct reference entry point for the analysis experiments.
infer :: Term -> Maybe Plan
infer = inferWith Transfer . compile False

-- Restrict group construction at the entry point only. Use the full
-- body when closing the invariant of an enclosing loop.
inferWith :: GroupPolicy -> Code -> Maybe Plan
inferWith Off _ = Nothing
inferWith Recurrent (KPair KZero _) = Nothing
inferWith policy h = listToMaybe [p | n <- [2..4], Just p <- [proveGroup body n]]
  where body = origins policy h
