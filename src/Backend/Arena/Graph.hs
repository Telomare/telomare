-- Structured SSA for the arena backend. Each block may read dominating definitions.
module Backend.Arena.Graph
  ( Graph, lower, lowerTerm, counts, valid, frameSize, lastUse
  , Block, Instr, BlockF(..), InstrF(..), Op(..), uses, lowerModule
  ) where

import Control.Monad.State.Strict
import qualified Data.IntMap.Strict as I
import qualified Data.IntSet as S
import qualified Data.Map.Strict as M
import Data.Foldable (toList)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Void (Void)
import Core.Library (Code, CodeF(..), CodePlan, Prim, compilePlan, indexCode,
                     matchPlanBranch, memoPlan, planId)
import Core.Term (Term)

type Ref = Int
data Op = Const | LeftOf !Ref | RightOf !Ref | Cons !Ref !Ref | Apply !Prim !Ref
  deriving (Eq, Ord)
-- The arena takes closed graphs. A module can additionally call a body
-- with a single state argument. Targets are separate from SSA references.
data InstrF t = Simple !Op
              | Loop !Ref !Ref !Ref !(BlockF (Ref, Ref) t)
              | Choose !Ref !(BlockF Ref t) !(BlockF Ref t)
              | Call !t !Ref
              deriving (Functor, Foldable)
data BlockF a t = Block [(Ref, InstrF t)] !a deriving (Functor, Foldable)
type Instr = InstrF Void
type Block a = BlockF a Void
type Graph = Block Ref

data Build t = Build { next :: !Int, segment :: !Ref, available :: !(M.Map Op Ref),
                       known :: !(I.IntMap Op), pending :: [(Ref, InstrF t)],
                       target :: CodePlan -> Maybe t }
type Gen t = State (Build t)

fresh :: Gen t Ref
fresh = do
  n <- gets next
  modify' (\s -> s { next = n + 1 })
  pure n

emit :: InstrF t -> Gen t Ref
emit op = do
  r <- fresh
  -- The last control result identifies the current straight-line segment.
  -- A query that emitted a loop or choice finishes in a different segment
  -- from the one it started in, so it can never suppress a later dispatch.
  modify' (\s -> s { pending = (r, op) : pending s,
                    segment = case op of Simple _ -> segment s; _ -> r })
  pure r

intern :: Op -> Gen t Ref
intern op = do
  hit <- gets (M.lookup op . available)
  case hit of
    Just r -> pure r
    Nothing -> do
      r <- emit (Simple op)
      modify' (\s -> s { available = M.insert op r (available s), known = I.insert r op (known s) })
      pure r

project :: Bool -> Ref -> Gen t Ref
project left x = do
  shape <- gets (I.lookup x . known)
  case shape of
    Just (Cons a b) -> pure (if left then a else b)
    Just Const -> pure x
    _ -> intern (if left then LeftOf x else RightOf x)

-- Leave definitions in their original scope. Only numbering escapes.
block :: Gen t a -> Gen t (BlockF a t)
block action = do
  outer <- get
  put outer { pending = [] }
  out <- action
  inner <- get
  put outer { next = next inner }
  pure (Block (pending inner) out)

lower :: Code -> Graph
lower = lowerPlan . indexCode

-- | Preserve sharing from Core through intrinsic selection and lowering.
lowerTerm :: Term -> Graph
lowerTerm = lowerPlan . compilePlan True

lowerPlan :: CodePlan -> Graph
lowerPlan = lowerWith (const Nothing)

lowerWith :: (CodePlan -> Maybe t) -> CodePlan -> BlockF Ref t
lowerWith select root = fst (prune (:[]) raw)
  where
    raw = evalState (lowerBlock 0 [root] pure) (Build 1 0 M.empty I.empty [] select)

-- Discover calls after pruning, with every loop boundary closed. Count sites
-- in each distinct body once, so reuse of a parent does not force its private
-- children out of line. Plan IDs are topological, with the root last.
-- Return dense function numbers in caller-before-callee order, entry first.
lowerModule :: Term -> NonEmpty (BlockF Ref Int)
lowerModule term = number entry :| map (number . snd) (I.toDescList rest)
  where
    root = compilePlan True term
    discover seen [] = seen
    discover seen (p:ps)
      | I.member i seen = discover seen ps
      | otherwise = discover (I.insert i (p,g) seen) (toList g ++ ps)
      where
        i = planId p
        g = lowerWith Just p
    bodies = discover I.empty [root]
    usesById = I.fromListWith (+) [(planId p, 1 :: Int) | (_,g) <- I.elems bodies, p <- toList g]
    -- Even singly referenced bodies can overwhelm instruction encoding
    -- when merged. Keep large functions as independent compilation units.
    private i (_,g) = I.lookup i usesById == Just 1 && null (drop 1024 (slots g))
    (inline, retained) = I.partitionWithKey private bodies
    ((_,entry), rest) = I.deleteFindMax retained
    indices = I.fromList (zip (reverse (I.keys retained)) [0..])
    -- Only reopen known private loops. A dead loop discarded by the
    -- first pass must remain opaque until it is pruned again.
    isPrivate p = I.member (planId p) inline
    select p = if isPrivate p then Nothing else Just p
    number (p,g) = fmap ((indices I.!) . planId) $
      if any isPrivate g then lowerWith select p else g

-- Each block inherits dominating simple operations through 'block', but
-- has a private table of lowered subprograms. A sibling cannot read its
-- definitions, even if the same plan runs on the same input reference.
lowerBlock :: Ref -> [CodePlan] -> (Ref -> Gen t a) -> Gen t (BlockF a t)
lowerBlock start cs finish = block $ do
  out <- memoPlan visit (\query -> pipeline query start cs)
  finish out
  where
    build query x plan = do
      here <- lift (gets segment)
      query plan (here,x)
    visit query op (_,x) = case op of
      Constant -> lift (intern Const)
      First -> lift (project True x)
      Second -> lift (project False x)
      Primitive p -> lift (intern (Apply p x))
      Both a b -> do
        l <- build query x a
        r <- build query x b
        lift (intern (Cons l r))
      Sequence steps -> pipeline query x steps
      Trip h -> lift $ do
        n <- project True x
        s <- project False x
        param <- fresh
        callee <- gets (\b -> target b h)
        let split y = (,) <$> project True y <*> project False y
        body <- case callee of
          Nothing -> lowerBlock param [h] split
          Just t -> block (emit (Call t param) >>= split)
        emit (Loop n s param body)
    pipeline _ x [] = pure x
    pipeline query x steps
      | Just (p,f,no,rest) <- matchPlanBranch steps = do
          c <- build query x p
          l <- lift (lowerBlock x [f] pure)
          r <- lift (lowerBlock x no pure)
          y <- lift (emit (Choose c l r))
          pipeline query y rest
    pipeline query x (c:rest) = build query x c >>= \y -> pipeline query y rest

uses :: Op -> [Ref]
uses Const = []
uses (Cons a b) = [a, b]
uses (Apply _ x) = [x]
uses (LeftOf x) = [x]
uses (RightOf x) = [x]

both :: (a, a) -> [a]
both (x, y) = [x, y]

-- Input instructions arrive in reverse order. Return live captures to the parent.
prune :: (a -> [Ref]) -> BlockF a t -> (BlockF a t, S.IntSet)
prune roots (Block ops out) = (Block kept out, free)
  where
    (kept, free) = foldl' visit ([], S.fromList (roots out)) ops
    visit (!acc, !live) (r, i)
      | S.notMember r live = (acc, live)
      | otherwise =
          let (j, refs) = case i of
                Simple op -> (i, S.fromList (uses op))
                Call _ x -> (i, S.singleton x)
                Loop n s arg body ->
                  let (b, caps) = prune both body
                  in (Loop n s arg b, S.insert n (S.insert s (S.delete arg caps)))
                Choose c l h ->
                  let (a, u) = prune (:[]) l
                      (b, v) = prune (:[]) h
                  in (Choose c a b, S.insert c (S.union u v))
          in ((r, j) : acc, S.union refs (S.delete r live))

-- Check dominance, scope and uniqueness before execution.
valid :: Graph -> Bool
valid g = check (:[]) (S.singleton 0) g && length ids == S.size (S.fromList ids)
  where
    ids = 0 : slots g
    check :: (a -> [Ref]) -> S.IntSet -> Block a -> Bool
    check roots env (Block ops out) = walk env ops
      where
        walk e [] = all (`S.member` e) (roots out)
        walk e ((r, i):rest) = ok && walk (S.insert r e) rest
          where
            ok = case i of
              Simple op -> all (`S.member` e) (uses op)
              Loop n s arg b -> all (`S.member` e) [n, s] && check both (S.insert arg e) b
              Choose c l h -> S.member c e && check (:[]) e l && check (:[]) e h

slots :: BlockF a t -> [Ref]
slots (Block ops _) = concatMap names ops
  where
    names (r, Loop _ _ arg b) = r : arg : slots b
    names (r, Choose _ l h) = r : slots l ++ slots h
    names (r, _) = [r]

-- Total instructions, pair constructors, projections, repeats and choices.
counts :: Block a -> [Int]
counts (Block ops _) = foldl' add [0, 0, 0, 0, 0] (map (count . snd) ops)
  where
    add a b = let xs = zipWith (+) a b in sum xs `seq` xs
    count (Simple (Cons _ _)) = [1, 1, 0, 0, 0]
    count (Simple (LeftOf _)) = [1, 0, 1, 0, 0]
    count (Simple (RightOf _)) = [1, 0, 1, 0, 0]
    count (Simple _) = [1, 0, 0, 0, 0]
    count (Loop _ _ _ b) = add [1, 0, 0, 1, 0] (counts b)
    count (Choose _ l r) = add [1, 0, 0, 0, 1] (add (counts l) (counts r))

frameSize :: Graph -> Int
frameSize graph = 1 + maximum (0 : slots graph)

-- Last-use scheduling. Compute captures bottom up, then assign slots in
-- program order. The continuation carries the live set after each operation.
type Env = I.IntMap Ref
type Live = S.IntSet
type Schedule a = (Live, Env -> Block a)

lastUse :: Graph -> Graph
lastUse graph = snd (schedule (:[]) (\f -> f) graph) (I.singleton 0 0)

schedule :: (a -> [Ref]) -> ((Ref -> Ref) -> a -> a) -> Block a -> Schedule a
schedule roots rename (Block ops out) = foldr plan finish ops
  where
    finish = (S.fromList (roots out), \e -> Block [] (rename (e I.!) out))
    plan (r, i) (after, rest) = (S.union through needed, build)
      where
        through = S.delete r after
        (needed, lowerOp) = prepare i
        build env =
          let keep = I.union (I.restrictKeys env through) (fst (I.split 0 env))
              dst = vacant keep
              instr = lowerOp env keep
              Block more answer = rest (I.insert r dst keep)
          in Block ((dst, instr) : more) answer

vacant :: Env -> Ref
vacant env = head [n | n <- [0..], S.notMember n used]
  where used = S.fromList (I.elems env)

-- Negative keys reserve physical slots across every instruction in a child,
-- even when its last local read precedes the parent continuation.
reserve :: Env -> Env
reserve env = I.fromList [(-1 - n, n) | n <- I.elems env]

prepare :: Instr -> (Live, Env -> Env -> Instr)
prepare (Simple op) = (S.fromList (uses op), lowerOp)
  where
    lowerOp env _ = Simple $ case op of
      Const -> Const
      Cons a b -> Cons (at a) (at b)
      Apply p a -> Apply p (at a)
      LeftOf a -> LeftOf (at a)
      RightOf a -> RightOf (at a)
      where at = (env I.!)
prepare (Choose c l h) = (S.insert c (S.union left right), lowerOp)
  where
    (left, yes) = schedule (:[]) (\f -> f) l
    (right, no) = schedule (:[]) (\f -> f) h
    lowerOp env keep =
      let arm needed build =
            let entry = I.union keep (I.restrictKeys env needed)
            in build (I.union entry (reserve keep))
      in Choose (env I.! c) (arm left yes) (arm right no)
prepare (Loop n s arg body) = (S.insert n (S.insert s captures), lowerOp)
  where
    (inputs, build) = schedule both (\f (a, b) -> (f a, f b)) body
    captures = S.delete arg inputs
    lowerOp env keep =
      let pinned = I.union keep (I.restrictKeys env captures)
          param = vacant pinned
          body' = build (I.insert arg param (I.union pinned (reserve pinned)))
      in Loop (env I.! n) (env I.! s) param body'
