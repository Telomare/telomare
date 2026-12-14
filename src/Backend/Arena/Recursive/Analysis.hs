{-# LANGUAGE LambdaCase #-}
-- Abstract interpretation of the root-annotated physical slot schedule.
module Backend.Arena.Recursive.Analysis (Costs(..), analyze) where

import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Roots as R
import qualified Backend.Arena.Machine as M
import Control.Monad (mzero,join,guard)
import Control.Monad.State.Strict
import Core.Library (Prim(..))
import qualified Data.IntMap.Strict as I
import qualified Data.IntSet as S

-- Suffix stands for the part of the recursive stack below the current
-- frame. Its cells are charged separately. Identity 0 means compressed.
data Value = Zero | Number | Test | Suffix | Pair Int Value Value deriving (Eq,Show)
type Slots = I.IntMap Value
type Check = StateT (Int,Int,Int) Maybe

scalar :: Value -> Bool
scalar Suffix = False
scalar (Pair i _ _) = i == 0
scalar _ = True

-- Mark before descending. A chain with two aliases per link has linear
-- size even though the tree obtained by unfolding it is exponential.
mark :: S.IntSet -> Value -> S.IntSet
mark seen (Pair i x y) | i /= 0 && S.notMember i seen =
  mark (mark (S.insert i seen) x) y
mark seen _ = seen

pair :: [Value] -> Value -> Value -> Check Value
pair _ Zero y | scalar y = pure (Pair 0 Zero y)
pair roots x y = do
  (next,peak,count) <- get
  let size = 1 + S.size (foldl' mark S.empty (x:y:roots))
  put (next+1,max peak size,count)
  pure (Pair next x y)

slot :: Slots -> Int -> Check Value
slot env r = lift (I.lookup r env)

simple :: Slots -> G.Op -> S.IntSet -> Check Value
simple env op roots = do
  live <- mapM (slot env) (S.toList roots)
  let split r = slot env r >>= \v -> case v of
        Pair _ x y -> pure (x,y)
        Zero -> pure (Zero,Zero)
        Number -> pure (Zero,Number)
        _ -> mzero
  case op of
    G.Const -> pure Zero
    G.LeftOf i -> fst <$> split i
    G.RightOf i -> snd <$> split i
    G.Cons i j -> join (pair live <$> slot env i <*> slot env j)
    G.Apply prim r -> do
      (x,y) <- split r
      guard (scalar x && scalar y)
      case prim of
        PDivmod -> pair live Number Number
        PLt -> pure Test
        _ -> pure Number

tick :: Int -> Check ()
tick n = modify' (\(next,peak,count) -> (next,peak,count+n))

-- Branch outcomes must match the abstract mode, stack and tag, except
-- for the numeric comparison which is explored both ways.
walk :: Slots -> [Bool] -> [(Int,R.Action)] -> Check (Slots,[Bool])
walk env bs [] = pure (env,bs)
walk env bs ((dst,ins):rest) = case ins of
  R.Do op roots -> do
    tick 1
    v <- simple env op roots
    walk (I.insert dst v env) bs rest
  R.If c l h -> do
    tick 2 -- Test and Move
    b:more <- pure bs
    v <- slot env c
    guard (case v of Zero -> not b; Pair {} -> b; Test -> True; _ -> False)
    let R.CodeBlock ops out = if b then h else l
    (env',left) <- walk env more ops
    result <- slot env' out
    walk (I.insert dst result env') left rest
  R.Repeat {} -> mzero

-- Forget all stale physical slots. Only the loop parameter and captures
-- may be observed in the body, and the captures must remain unchanged.
type Body = R.CodeBlock (Int,Int)
transition :: Slots -> Int -> Body -> [Bool] -> Value -> Check (Value,Value)
transition captures arg (R.CodeBlock ops (flag,out)) route input = do
  guard (I.notMember arg captures && all scalar captures)
  (env,[]) <- walk (I.insert arg input captures) route ops
  guard (I.isSubmapOf captures env)
  (,) <$> slot env flag <*> slot env out

one :: Value
one = Pair 0 Zero Zero

-- Input and output shapes, including tag compression, establish the
-- induction step for the next iteration. Negative IDs denote old cells.
data Role = Stop | Resume | Combine | Descend | Base
checkRole :: Slots -> Int -> Body -> Role -> Maybe (Int,Int)
checkRole captures arg body role = do
  let frame0 = Pair (-3) (Pair 0 Zero Number) Suffix
      frame1 = Pair (-3) (Pair (-4) one Number) Suffix
      (path,mode,stack,charge) = case role of
        Stop -> ([False,False],Zero,Zero,0)
        Resume -> ([False,True,False],Zero,frame0,2)
        Combine -> ([False,True,True],Zero,frame1,2)
        Descend -> ([True,False],one,Suffix,1)
        Base -> ([True,True],one,Suffix,0)
      input = Pair (-1) mode (Pair (-2) Number stack)
  ((flag,out),(_,peak,count)) <- runStateT (transition captures arg body path input) (1,0,0)
  let shape m valid = case out of
        Pair _ tag (Pair _ value stk) -> tag == m && scalar value && valid stk
        _ -> False
  guard (case role of
    Stop -> flag == Zero && scalar out
    Resume -> flag == one && shape one (\case
      Pair _ (Pair _ tag saved) Suffix -> tag == one && scalar saved
      _ -> False)
    Combine -> flag == one && shape Zero (== Suffix)
    Descend -> flag == one && shape one (\case
      Pair _ (Pair 0 Zero saved) Suffix -> scalar saved
      _ -> False)
    Base -> flag == one && shape Zero (== Suffix))
  pure (peak-charge,count+1) -- Back

-- For J binary joins the machine performs J descents, J resumptions,
-- J combines, J+1 base cases and one final stop. A separate power loop
-- (when present) takes n+1 iterations to construct the recursion fuel.
data Costs = Costs { fixed :: !Int, perInput :: !Int, perJoin :: !Int, extra :: !Int }

-- The pinned roots and fuel must all be immediate. Start each path with
-- a fresh abstract parameter and only the mapped invariant slots. The
-- suffix is charged by the evaluator, so subtract the larger of the two
-- endpoint frame costs when accounting for transition-local storage.
analyze :: Bool -> G.Graph -> Maybe Costs
analyze linear graph = do
  let R.CodeBlock ops out = M.rootProgram graph
      component = Pair 0 Zero Number
      start = I.singleton 0 (Pair (-1) component component)
      loop (_,R.Repeat {}) = True
      loop _ = False
      before env xs = do
        let (prefix,rest) = break loop xs
        (env',[]) <- walk env [] prefix
        pure (env',rest)
      run = do
        (env,rest) <- before start ops
        (power,entry,remaining) <- if linear then pure (0,env,rest) else do
          (dst,R.Repeat fuel initial arg keep body):xs <- pure rest
          guard . scalar =<< slot env fuel
          Pair _ x y <- slot env initial
          guard (scalar x && scalar y && S.isSubsetOf keep (I.keysSet env))
          let captures = I.restrictKeys env keep
          tick 1 -- Enter
          (_,_,lo) <- get
          (flag,v@(Pair _ a b)) <- transition captures arg body [] (Pair (-2) Number Number)
          tick 1 -- Back
          (_,_,hi) <- get
          guard (flag == one && scalar a && scalar b)
          (entry,remaining) <- before (I.insert dst v captures) xs
          pure (hi-lo,entry,remaining)
        (dst,R.Repeat fuel initial arg keep body):xs <- pure remaining
        guard . scalar =<< slot entry fuel
        Pair _ tag (Pair _ value Zero) <- slot entry initial
        guard (tag == one && scalar value && S.isSubsetOf keep (I.keysSet entry))
        let captures = I.restrictKeys entry keep
        costs <- lift (mapM (checkRole captures arg body) [Stop,Resume,Combine,Descend,Base])
        (final,[]) <- walk (I.insert dst Number captures) [] xs
        guard . scalar =<< slot final out
        tick 2 -- Enter and Halt
        pure (power,costs)
  ((power,costs),(_,peak,outer)) <- runStateT run (1,1,0)
  [stop,resume,combine,descend,base] <- pure (map snd costs)
  pure (Costs (outer+stop+base) power (resume+combine+descend+base)
              (maximum (peak:map fst costs)))
