-- Recognize the two loops of a whole-step map before SSA slot reuse.
-- The original tape remains authoritative for all unsupported inputs.
module Backend.Arena.ScalarMap (Plan, recognize, execute) where

import qualified Backend.Arena.Graph as G
import Backend.Arena.Graph (Graph, Block(..), Instr(..), Op(..))
import qualified Backend.Arena.Machine as M
import Backend.Arena.Workspace (VM)
import Control.Monad (guard)
import Control.Monad.Trans.Class (lift)
import Core.Library (Prim(..))
import Data.Array.ST (readArray, writeArray)
import Data.Bits (bit)

data Element = Add !M.V | Less !M.V | SquareAdd !M.V
data Plan = Plan !Element !Int !Int

-- Match every edge, including the initial fuel, both continuation flags,
-- and the returned state. A changed lowering simply misses this optimization.
recognize :: Graph -> M.Flat -> Maybe Plan
recognize graph@(Block ops out) tape = do
  [(values,Simple (RightOf 0)),(state,Simple l),(zero,Simple Const),
   (input,Simple r),(fuel,Simple f),(start,Simple s),
   (mapped,Loop n a param forward),(revFuel,Simple rf),
   (reversed,Loop m b revParam backward),(result,Simple rr),(pair,Simple p)] <- pure ops
  guard (l == LeftOf values && r == RightOf values &&
         f == Cons zero input && s == Cons input zero && n == fuel && a == start &&
         rf == LeftOf mapped && m == revFuel && b == mapped &&
         rr == RightOf reversed && p == Cons state result && out == pair)
  element <- matchForward zero param forward
  matchReverse zero revParam backward
  -- Each of the two disjoint loops visits any given instruction at most
  -- once per element, plus one terminating pass. Only Cons can allocate
  -- on guarded inputs (including the intermediate arithmetic arguments).
  [_,pairs,_,_,_] <- pure (G.counts graph)
  pure (Plan element (M.instructionCount tape) pairs)

-- The forward loop consumes (remaining, reversed) and stops at zero.
matchForward :: Int -> Int -> Block (Int,Int) -> Maybe Element
matchForward z arg (Block ops result) = do
  [(xs,Simple l),(choice,Choose test (Block stop done) (Block more next)),
   (flag,Simple fl),(value,Simple val)] <- pure ops
  guard (l == LeftOf arg && test == xs && fl == LeftOf choice &&
         val == RightOf choice && result == (flag,value))
  [(acc,Simple r),(initial,Simple i),(halt,Simple h)] <- pure stop
  guard (r == RightOf arg && i == Cons acc z && h == Cons z initial && done == halt)
  (one,Simple unit):(rest,Simple tailOp):(x,Simple headOp):body <- pure more
  guard (unit == Cons z z && tailOp == RightOf xs && headOp == LeftOf xs)
  (go,Simple g):(state,Simple s):(ys,Simple (Cons y prev)):(old,Simple oldOp):expr
    <- pure (reverse body)
  guard (g == Cons one state && s == Cons rest ys && oldOp == RightOf arg &&
         prev == old && next == go)
  matchElement z one x y expr

-- Expression instructions arrive in reverse definition order.
matchElement :: Int -> Int -> Int -> Int -> [(Int,Instr)] -> Maybe Element
matchElement z one x y expr = do
  (out,Simple (Apply prim src)):(args,Simple (Cons lhs rhs)):defs <- pure expr
  guard (out == y && src == args)
  let literal ref [] | ref == z = Just 0
                     | ref == one = Just 1
      literal ref ((v,Simple (Cons a b)):more)
        | ref == v && a == z = (1+) <$> literal b more
      literal _ _ = Nothing
  case prim of
    PLt | lhs == x -> Less <$> literal rhs defs
    PAdd | lhs == x -> Add <$> literal rhs defs
    PAdd -> case reverse defs of
      (xx,Simple (Cons a b)):(sq,Simple (Apply PMul t)):constants
        | a == x && b == x && t == xx && lhs == sq ->
            SquareAdd <$> literal rhs (reverse constants)
      _ -> Nothing
    _ -> Nothing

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
execute (Plan element ticks pairs) steps a state input = do
  used <- lift (M.occupancy a)
  let limit = min (steps `div` ticks) ((M.cap a - used) `div` pairs) - 1
      scan !n v
        | n > limit = pure Nothing
        | v == 0 = build n 0
        | n == limit = pure Nothing
        | M.ordinary v = do
            x <- M.left a v
            t <- M.right a v
            save n x t
        -- A numeral tail encodes a run of zeros. Reject wide tails
        -- before hostSplit could allocate a predecessor.
        | v <= fromIntegral (limit-n) = save n 0 (v-1)
        | otherwise = pure Nothing
      save !n x t
        | x >= bit 63 = pure Nothing
        | otherwise = case element of
            Add k -> put n (x+k) t
            Less k -> put n (if x < k then 1 else 0) t
            SquareAdd k | x < bit 31 -> put n (x*x+k) t
                        | otherwise -> pure Nothing
      put !n y t
        | y >= bit 63 = pure Nothing
        | otherwise = lift (writeArray (M.stack a) (n+1) y) >> scan (n+1) t
      build 0 !xs = Just <$> M.hostPair a state xs
      build n !xs = do
        x <- lift (readArray (M.stack a) n)
        M.hostPair a x xs >>= build (n-1)
  scan 0 input
