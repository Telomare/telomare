-- Experimental structured SSA. Each block may read dominating definitions.
module Backend.Arena.Graph (Mode(..),Graph,lower,counts,execute,valid,packed,frameSize,lastUse,Release(..),Block(..),Instr(..),Op(..),uses) where

import Control.Monad.State.Strict
import Control.Monad.ST
import Data.Array.ST
import qualified Data.IntMap.Strict as I
import qualified Data.IntSet as S
import qualified Data.Map.Strict as M
import Core.Library
import Core.Value

type Ref = Int
data Mode = Basic | Branch deriving Eq
data Op = Const | LeftOf !Ref | RightOf !Ref | Cons !Ref !Ref | Apply !Prim !Ref
  deriving (Eq,Ord)
data Instr = Simple !Op
           | Loop !Ref !Ref !Ref !(Block (Ref,Ref))
           | Choose !Ref !(Block Ref) !(Block Ref)
data Block a = Block [(Ref,Instr)] !a
type Graph = Block Ref

data Build = Build { next :: !Int, available :: !(M.Map Op Ref),
                     known :: !(I.IntMap Op), pending :: [(Ref,Instr)] }
type Gen = State Build

fresh :: Gen Ref
fresh = do
  n <- gets next
  modify' (\s -> s {next=n+1})
  pure n

emit :: Instr -> Gen Ref
emit op = do
  r <- fresh
  modify' (\s -> s {pending=(r,op):pending s})
  pure r

intern :: Op -> Gen Ref
intern op = do
  hit <- gets (M.lookup op . available)
  case hit of
    Just r -> pure r
    Nothing -> do
      r <- emit (Simple op)
      modify' (\s -> s {available=M.insert op r (available s),known=I.insert r op (known s)})
      pure r

project :: Bool -> Ref -> Gen Ref
project left x = do
  shape <- gets (I.lookup x . known)
  case shape of
    Just (Cons a b) -> pure (if left then a else b)
    Just Const -> pure x
    _ -> intern (if left then LeftOf x else RightOf x)

-- Leave definitions in their original scope. Only numbering escapes.
block :: Gen a -> Gen (Block a)
block action = do
  outer <- get
  put outer {pending=[]}
  out <- action
  inner <- get
  put outer {next=next inner}
  pure (Block (pending inner) out)

lower :: Mode -> Code -> Graph
lower mode code = fst (prune (:[]) raw)
  where
    raw = evalState (block (build 0 code)) (Build 1 M.empty I.empty [])
    build _ KZero = intern Const
    build x KFst = project True x
    build x KSnd = project False x
    build x (KPrim p) = intern (Apply p x)
    build x (KPair a b) = do
      l <- build x a
      r <- build x b
      intern (Cons l r)
    build x (KSeq cs) = pipeline x cs
    build x (KRepeat h) = do
      n <- project True x
      s <- project False x
      param <- fresh
      body <- block $ do
        y <- build param h
        (,) <$> project True y <*> project False y
      emit (Loop n s param body)
    pipeline x [] = pure x
    -- Match the complete expansion of Core.Term.cond after intrinsic selection.
    pipeline x (KPair p (KPair (KPair KZero KZero) (KSeq [])):
                KRepeat (KPair KZero (KPair KZero g)):
                KRepeat (KPair KZero f):rest)
      | mode == Branch, Just no <- stripSnd g = do
          c <- build x p
          l <- block (build x f)
          r <- block (build x no)
          y <- emit (Choose c l r)
          pipeline y rest
    pipeline x (c:cs) = build x c >>= flip pipeline cs
    stripSnd KSnd = Just (KSeq [])
    stripSnd (KSeq (KSnd:cs)) = Just (KSeq cs)
    stripSnd _ = Nothing

uses :: Op -> [Ref]
uses Const = []
uses (Cons a b) = [a,b]
uses (Apply _ x) = [x]
uses (LeftOf x) = [x]
uses (RightOf x) = [x]

both :: (a,a) -> [a]
both (x,y) = [x,y]

-- Input instructions arrive in reverse order. Return live captures to the parent.
prune :: (a -> [Ref]) -> Block a -> (Block a,S.IntSet)
prune roots (Block ops out) = (Block kept out,free)
  where
    (kept,free) = foldl' visit ([],S.fromList (roots out)) ops
    visit (!acc,!live) (r,i)
      | S.notMember r live = (acc,live)
      | otherwise =
          let (j,refs) = case i of
                Simple op -> (i,S.fromList (uses op))
                Loop n s arg body ->
                  let (b,caps) = prune both body
                  in (Loop n s arg b,S.insert n (S.insert s (S.delete arg caps)))
                Choose c l h ->
                  let (a,u) = prune (:[]) l
                      (b,v) = prune (:[]) h
                  in (Choose c a b,S.insert c (S.union u v))
          in ((r,j):acc,S.union refs (S.delete r live))

-- Check dominance, scope and uniqueness before execution.
valid :: Graph -> Bool
valid g = check (:[]) (S.singleton 0) g && length ids == S.size (S.fromList ids)
  where
    ids = 0:slots g
    check :: (a -> [Ref]) -> S.IntSet -> Block a -> Bool
    check roots env (Block ops out) = walk env ops
      where
        walk e [] = all (`S.member` e) (roots out)
        walk e ((r,i):rest) = ok && walk (S.insert r e) rest
          where
            ok = case i of
              Simple op -> all (`S.member` e) (uses op)
              Loop n s arg b -> all (`S.member` e) [n,s] && check both (S.insert arg e) b
              Choose c l h -> S.member c e && check (:[]) e l && check (:[]) e h

slots :: Block a -> [Ref]
slots (Block ops _) = concatMap names ops
  where
    names (r,Loop _ _ arg b) = r:arg:slots b
    names (r,Choose _ l h) = r:slots l ++ slots h
    names (r,_) = [r]

-- Total instructions, pair constructors, projections, repeats and choices.
counts :: Block a -> [Int]
counts (Block ops _) = foldl' add [0,0,0,0,0] (map (count . snd) ops)
  where
    add a b = let xs = zipWith (+) a b in sum xs `seq` xs
    count (Simple (Cons _ _)) = [1,1,0,0,0]
    count (Simple (LeftOf _)) = [1,0,1,0,0]
    count (Simple (RightOf _)) = [1,0,1,0,0]
    count (Simple _) = [1,0,0,0,0]
    count (Loop _ _ _ b) = add [1,0,0,1,0] (counts b)
    count (Choose _ l r) = add [1,0,0,0,1] (add (counts l) (counts r))

execute :: Graph -> Val -> Val
execute graph = runGraph
  where
    bound = frameSize graph - 1
    runGraph x = runST $ do
      mem <- newArray (0,bound) zeroV
      writeArray mem 0 x
      ref <- runBlock mem graph
      readArray mem ref

runBlock :: STArray s Ref Val -> Block a -> ST s a
runBlock mem (Block ops out) = mapM_ runOp ops >> pure out
  where
    load = readArray mem
    runOp (r,i) = do
      !y <- case i of
        Simple Const -> pure zeroV
        Simple (LeftOf a) -> fstV <$> load a
        Simple (RightOf a) -> sndV <$> load a
        Simple (Cons a b) -> pairV <$> load a <*> load b
        Simple (Apply p a) -> primVal p <$> load a
        Choose c l h -> do
          v <- load c
          runBlock mem (if isZero v then l else h) >>= load
        Loop n s arg b -> do
          let step !fuel !state
                | isZero fuel = pure state
                | otherwise = do
                    writeArray mem arg state
                    (flag,result) <- runBlock mem b
                    k <- load flag
                    z <- load result
                    if isZero k then pure z else step (sndV fuel) z
          fuel <- load n
          load s >>= step fuel
      writeArray mem r y

frameSize :: Graph -> Int
frameSize graph = 1 + maximum (0:slots graph)

-- Physical slot layout after SSA validation. A child may use the parent's
-- future result slot as scratch. All earlier parent bindings remain intact.
packed :: Graph -> Graph
packed = layout (I.singleton 0 0) 1 (\f -> f)
  where
    layout :: I.IntMap Ref -> Ref -> ((Ref -> Ref) -> a -> a) -> Block a -> Block a
    layout env start result (Block ops out) = walk env start [] ops
      where
        walk e _ acc [] = Block (reverse acc) (result (e I.!) out)
        walk e n acc ((r,i):rest) = walk (I.insert r n e) (n+1) ((n,op):acc) rest
          where
            at = (e I.!)
            child = layout e n (\f -> f)
            op = case i of
              Choose c l h -> Choose (at c) (child l) (child h)
              Loop fuel s p body ->
                let b = layout (I.insert p n e) (n+1) (\f (a,z) -> (f a,f z)) body
                in Loop (at fuel) (at s) n b
              Simple instr -> Simple $ case instr of
                Const -> Const
                Cons a b -> Cons (at a) (at b)
                Apply p a -> Apply p (at a)
                LeftOf a -> LeftOf (at a)
                RightOf a -> RightOf (at a)

-- Last-use scheduling. Compute captures bottom up, then assign slots in
-- program order. The continuation carries the live set after each operation.
type Env = I.IntMap Ref
type Live = S.IntSet
type Schedule a = (Live,Env -> Block a)

data Release = Reuse | Edges | Eager deriving Eq

lastUse :: Release -> Graph -> Graph
lastUse clear graph = snd (schedule clear (:[]) (\f -> f) graph) (I.singleton 0 0)

schedule :: Release -> (a -> [Ref]) -> ((Ref -> Ref) -> a -> a) -> Block a -> Schedule a
schedule clear roots rename (Block ops out) = foldr plan finish ops
  where
    finish = (S.fromList (roots out),\e -> Block [] (rename (e I.!) out))
    plan (r,i) (after,rest) = (S.union through needed,build)
      where
        through = S.delete r after
        (needed,lowerOp) = prepare clear i
        build env =
          let keep = I.union (I.restrictKeys env through) (fst (I.split 0 env))
              dst = vacant keep
              (instr,dirty) = lowerOp env keep
              Block more answer = rest (I.insert r dst keep)
              clean = wipes (clear == Eager || (clear == Edges && control)) (S.delete dst dirty)
              control = case i of
                Simple _ -> False
                _ -> True
          in Block ((dst,instr):clean ++ more) answer

vacant :: Env -> Ref
vacant env = head [n | n <- [0..],S.notMember n used]
  where used = S.fromList (I.elems env)

wipes :: Bool -> Live -> [(Ref,Instr)]
wipes False _ = []
wipes True dirty = [(n,Simple Const) | n <- S.toList dirty]

-- Physical slots whose bindings disappear at a control-flow boundary.
lost :: Env -> Env -> Live
lost old new = S.difference (S.fromList (I.elems old)) (S.fromList (I.elems new))

-- Negative keys reserve physical slots across every instruction in a child,
-- even when its last local read precedes the parent continuation.
reserve :: Env -> Env
reserve env = I.fromList [(-1-n,n) | n <- I.elems env]

prepare :: Release -> Instr -> (Live,Env -> Env -> (Instr,Live))
prepare _ (Simple op) = (S.fromList (uses op),lowerOp)
  where
    lowerOp env keep = (Simple mapped,lost env keep)
      where
        at = (env I.!)
        mapped = case op of
          Const -> Const
          Cons a b -> Cons (at a) (at b)
          Apply p a -> Apply p (at a)
          LeftOf a -> LeftOf (at a)
          RightOf a -> RightOf (at a)
prepare clear (Choose c l h) = (S.insert c (S.union left right),lowerOp)
  where
    (left,yes) = schedule clear (:[]) (\f -> f) l
    (right,no) = schedule clear (:[]) (\f -> f) h
    lowerOp env keep =
      let arm needed build =
            let entry = I.union keep (I.restrictKeys env needed)
                Block ops y = build (I.union entry (reserve keep))
            in Block (wipes (clear /= Reuse) (lost env entry) ++ ops) y
          a@(Block _ x) = arm left yes
          b@(Block _ y) = arm right no
          dirty = S.difference (S.fromList [x,y]) (S.fromList (I.elems keep))
      in (Choose (env I.! c) a b,dirty)
prepare clear (Loop n s arg body) = (S.insert n (S.insert s captures),lowerOp)
  where
    (inputs,build) = schedule clear both (\f (a,b) -> (f a,f b)) body
    captures = S.delete arg inputs
    lowerOp env keep =
      let pinned = I.union keep (I.restrictKeys env captures)
          param = vacant pinned
          Block ops result = build (I.insert arg param (I.union pinned (reserve pinned)))
          scratch = S.difference (S.fromList (both result)) (S.fromList (I.elems pinned))
          -- Fuel and state have been loaded by the loop driver. The same
          -- prologue also releases the previous iteration's outputs.
          clean = wipes (clear /= Reuse) (S.delete param (S.union scratch (lost env pinned)))
          dirty = S.unions [lost env keep,scratch,S.singleton param]
      in (Loop (env I.! n) (env I.! s) param (Block (clean ++ ops) result),dirty)
