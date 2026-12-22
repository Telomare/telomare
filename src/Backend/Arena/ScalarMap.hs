-- Recognize whole-step maps and chains of maps before SSA slot reuse.
-- The original tape remains authoritative for all unsupported inputs.
module Backend.Arena.ScalarMap (Plan, recognize, execute) where

import qualified Backend.Arena.Graph as G
import Backend.Arena.Graph (Graph, Block, Instr, BlockF(..), InstrF(..), Op(..))
import qualified Backend.Arena.Machine as M
import Backend.Arena.Workspace (VM)
import Control.Monad (guard)
import Control.Monad.Trans.Class (lift)
import Core.Library (Prim(..))
import Data.Array.ST (readArray, writeArray)
import Data.Bits (bit)
import qualified Data.IntMap.Strict as IM
import Data.List (partition)

data Element = Add !M.V | Less !M.V | Square
data Plan = Plan ![Element] !Int !Int

-- State may be projected between stages. Remove only that definition,
-- checking its source and the final pair. Every remaining instruction
-- must belong to the input projection or to a complete map stage.
recognize :: Graph -> M.Flat -> Maybe Plan
recognize graph@(Block ops out) tape = do
  (pair,Simple (Cons state result)):body <- pure (reverse ops)
  guard (pair == out)
  ([(_,Simple (LeftOf values))],rest) <- pure (partition ((== state) . fst) body)
  first:second:(input,Simple (RightOf source)):stages <- pure (reverse rest)
  (z,v) <- case (first,second) of
    ((r,Simple (RightOf 0)),(zero,Simple Const)) -> Just (zero,r)
    ((zero,Simple Const),(r,Simple (RightOf 0))) -> Just (zero,r)
    _ -> Nothing
  guard (source == v && values == v)
  pipeline <- matchStages z input result stages
  -- Each disjoint loop visits a tape location at most n+1 times.
  -- Only Cons can allocate on guarded inputs. Both loops per stage
  -- construct their flag as (0,0), which is always immediate.
  [_,pairs,_,_,_] <- pure (G.counts graph)
  let allocating = pairs - 2 * length pipeline
  guard (allocating > 0)
  pure (Plan (concat pipeline) (M.instructionCount tape) allocating)

matchStages :: Int -> Int -> Int -> [(Int,Instr)] -> Maybe [[Element]]
matchStages z input result ops = do
  (fuel,Simple f):(start,Simple s):(mapped,Loop n a param forward):
    (revFuel,Simple rf):(reversed,Loop m b revParam backward):
    (output,Simple rr):more <- pure ops
  guard (f == Cons z input && s == Cons input z && n == fuel && a == start &&
         rf == LeftOf mapped && m == revFuel && b == mapped && rr == RightOf reversed)
  elements <- matchForward z param forward
  matchReverse z revParam backward
  if null more then guard (output == result) >> pure [elements]
    else (elements:) <$> matchStages z output result more

-- The forward loop consumes (remaining, reversed) and stops at zero.
matchForward :: Int -> Int -> Block (Int,Int) -> Maybe [Element]
matchForward z arg (Block ops result) = do
  [(xs,Simple l),(choice,Choose test (Block stop done) (Block more next)),
   (flag,Simple fl),(value,Simple val)] <- pure ops
  guard (l == LeftOf arg && test == xs && fl == LeftOf choice &&
         val == RightOf choice && result == (flag,value))
  [(acc,Simple r),(initial,Simple i),(halt,Simple h)] <- pure stop
  guard (r == RightOf arg && i == Cons acc z && h == Cons z initial && done == halt)
  (go,Simple (Cons one stateRef)):(state,Simple (Cons rest ysRef)):
    (ys,Simple (Cons y prev)):(old,Simple oldOp):body <- pure (reverse more)
  guard (stateRef == state && ysRef == ys && oldOp == RightOf arg &&
         prev == old && next == go)
  -- In a composed lambda the tail projection can follow arithmetic.
  let projection (_,Simple op) = op == LeftOf xs || op == RightOf xs
      projection _ = False
      (projections,expr) = partition projection body
  [(x,Simple (LeftOf _))] <- pure (filter ((/= rest) . fst) projections)
  Just (Simple (RightOf _)) <- pure (lookup rest projections)
  matchElements z one x y (reverse expr)

-- Only accept a linear chain from head to result. Literal definitions
-- can be shared across operations. No other consumers or captures are
-- allowed, including dependencies on an earlier intermediate.
matchElements :: Int -> Int -> Int -> Int -> [(Int,Instr)] -> Maybe [Element]
matchElements z one x y = go (IM.singleton z 0) x []
  where
    go constants current acc [] = do
      guard (current == y && not (null acc) && IM.lookup one constants == Just 1)
      pure (reverse acc)
    go constants current acc ((ref,Simple (Cons a b)):more)
      | a == z = do
          k <- IM.lookup b constants
          guard (k < bit 31 - 1)
          go (IM.insert ref (k+1) constants) current acc more
      | a == current = do
          (dst,Simple (Apply prim src)):rest <- pure more
          guard (src == ref)
          op <- case prim of
            PMul | b == current -> Just Square
            PAdd -> Add <$> IM.lookup b constants
            PLt -> Less <$> IM.lookup b constants
            _ -> Nothing
          go constants dst (op:acc) rest
    go _ _ _ _ = Nothing

matchReverse :: Int -> Int -> Block (Int,Int) -> Maybe ()
matchReverse z arg (Block ops result) = do
  [(one,Simple unit),(xs,Simple l),(rest,Simple t),(x,Simple h),
   (acc,Simple r),(ys,Simple c),(state,Simple s)] <- pure ops
  guard (unit == Cons z z && l == LeftOf arg && t == RightOf xs &&
         h == LeftOf xs && r == RightOf arg && c == Cons x acc &&
         s == Cons rest ys && result == (one,state))

-- Reserve enough instructions and free cells for the original tape,
-- even without collection. Division avoids overflowing a product. The
-- stack is idle between boundary counting and output. No collection or
-- allocation occurs during the scan and only immediate results are saved.
execute :: Plan -> Int -> M.Arena s -> M.V -> M.V -> VM s (Maybe M.V)
execute (Plan elements ticks pairs) steps a state input = do
  used <- lift (M.occupancy a)
  let limit = min (steps `div` ticks) ((M.cap a - used) `div` pairs) - 1
      scan !n v
        | n > limit = pure Nothing
        | v == 0 = build n 0
        | n == limit = pure Nothing
        | M.ordinary v = do
            x <- M.left a v
            t <- M.right a v
            apply n t elements x
        -- A numeral tail encodes a run of zeros. Reject wide tails
        -- before hostSplit could allocate a predecessor.
        | v <= fromIntegral (limit-n) = apply n (v-1) elements 0
        | otherwise = pure Nothing
      -- Check every intermediate before a later comparison can mask an
      -- overflow. A miss leaves only scratch entries, never arena cells.
      apply !n t ops !x
        | x >= bit 63 = pure Nothing
        | otherwise = case ops of
            [] -> lift (writeArray (M.stack a) (n+1) x) >> scan (n+1) t
            Add k : rest -> apply n t rest (x+k)
            Less k : rest -> apply n t rest (if x < k then 1 else 0)
            Square : rest | x < bit 31 -> apply n t rest (x*x)
                          | otherwise -> pure Nothing
      build 0 !xs = Just <$> M.hostPair a state xs
      build n !xs = do
        x <- lift (readArray (M.stack a) n)
        M.hostPair a x xs >>= build (n-1)
  scan 0 input
