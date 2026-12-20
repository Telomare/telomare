module Search (search, steps, discover, propose) where

import Control.Monad (guard)
import Control.Monad.State.Strict
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (minimumBy,nub)
import Data.Maybe (listToMaybe, isNothing, isJust)
import Data.Ord (comparing)
import Certificate (Lemmas,Certificate(..))
import Extract
import Logic
import Surface.IR
import Surface.Linear (cone, lvar, lscale, lvars, unsat)

steps :: Proof -> Int
steps Clash = 1
steps (Cases _ ps) = 1 + sum (map steps ps)

-- Spend one unit per visited node across all branches. A failure to
-- close any branch leaves the whole goal open.
search :: Int -> Problem -> Maybe Proof
search fuel problem = evalStateT (visit problem) fuel
  where
    -- The first formula is the negated goal. Prefer splits connected
    -- to it by rows already known, regardless of allocation order.
    target = IS.unions (map variables (take 1 problem))
    visit :: Problem -> StateT Int Maybe Proof
    visit fs = do
      left <- get
      guard (left > 0)
      put (left - 1)
      let (rows,choices) = unpack fs
      if unsat rows then pure Clash else do
        guard (not (null choices))
        let live = IS.unions (map lvars rows)
            focus = IS.unions (target : map lvars (cone rows target))
            rank (_,arms) =
              let vs = variables (Any arms)
              in (not (null arms), IS.disjoint focus vs, IS.disjoint live vs, length arms)
            (i,alts) = minimumBy (comparing rank) (zip [0..] choices)
            rest = map Row rows ++ map Any (take i choices ++ drop (i+1) choices)
        Cases i <$> mapM (\a -> visit (a:rest)) alts

-- Search heuristics only. Try small directly recursive functions.
discover :: Program -> (Lemmas,IM.IntMap Int)
discover p = (IM.union predicates (IM.mapMaybe candidate (IM.difference choices predicates)),
              IM.mapMaybeWithKey assumeZero open)
  where
    -- Only search for lemmas used directly by a body with an open goal.
    open = IM.fromListWith (++) [(i,[fs]) | Goal i _ fs <- extract IM.empty p, isNothing (search 128 fs)]
    needed = IS.unions [blockCalls (maybe (progMain p) instBody (IM.lookup i (progInsts p)))
                       | i <- IM.keys open]
    -- Parameter ids start at zero. Replay checks every caller including
    -- recursive calls, even when the result is unused.
    assumeZero k problems = do
      f <- IM.lookup k (progInsts p)
      guard (not (instContract f) && instMeasure f == Nothing)
      listToMaybe [i | (i,_) <- zip [0..] (instParams f)
                     , let fact = Row (lscale (-1) (lvar i))
                     , all (\fs -> isJust (search 128 (fact:fs))) problems]
    choices = IM.filter eligible (IM.restrictKeys (progInsts p) needed)
    eligible f =
      let body = erase (instBody f)
      in length (instParams f) <= 2 && IS.member (instId f) (blockCalls body) && size body <= 32
    predicates = IM.mapMaybe recognize choices
    recognize f = do
      guard (length (instParams f) == 1)
      guard (any (\i -> maybe False instIsNat (IM.lookup i (progInsts p)))
                  (IS.toList (blockCalls (instBody f))))
      (Recognizes,) <$> search 128 (induction p f Recognizes)
    candidate f = do
      let fit = [Affine (fromInteger a) (fromInteger (b-a))
                | Just a <- [sample f 0], Just b <- [sample f 1], b >= a]
          lists = [Produces c | not (IM.null predicates), length (instParams f) == 1,
                                c <- [Always,OnList,OnNat]]
          templates = lists ++ nub (fit ++ [Affine 0 1,Affine 1 1,Affine 1 0])
      listToMaybe [(claim,q) | claim <- templates,
                              Just q <- [search 128 (induction p f claim)]]
    size :: Block -> Int
    size (Block ss _) = length ss + sum [size a + size b | SLet _ (RIf _ a b) <- ss]

propose :: Program -> Maybe Certificate
propose p = do
  let (lemmas,pre) = discover p
      (required,optional) = obligations pre (IM.map fst lemmas) p
  qs <- mapM (\(Goal _ _ fs) -> search 128 fs) required
  pure (Certificate lemmas pre qs (IM.mapMaybe (search 128) optional))
