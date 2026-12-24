{-# LANGUAGE DeriveAnyClass #-}
module Runtime.Image (Image, resolve, evaluate, executable, runImage, prepareInput, prepareWith, snapshot) where

import Data.Functor.Identity (runIdentity)
import Data.Binary (Binary, decode, encode)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.Map.Strict as M
import GHC.Generics (Generic)
import Numeric.Natural (Natural)

import Runtime.Primitive (Prim, primVal)
import Runtime.Value
import Surface.IR

data Image = Image (IM.IntMap Expr) Expr deriving (Generic, Binary)
data Expr = Slot !Int | Literal !Natural | Bind Expr Expr
          | Pair Expr Expr | First Expr | Second Expr | Op Prim Expr Expr
          | Branch Expr Expr Expr | Call !Int [Expr]
  deriving (Generic, Binary)

executable :: Program -> Program
executable program = erased {progInsts = live}
  where
    erased = eraseProgram program
    insts = progInsts erased
    root = progMain erased
    -- Functions called exclusively by proofs disappear with their callers.
    live = IM.restrictKeys insts (visit IS.empty (blockCalls root))
    visit seen pending = case IS.minView pending of
      Nothing -> seen
      Just (i,rest) ->
        let seen' = IS.insert i seen
            next = blockCalls (instBody (insts IM.! i)) IS.\\ seen'
        in visit seen' (IS.union rest next)

resolve :: Program -> Image
resolve (Program insts root (a,b,s,i) _) = Image (IM.map function insts) entry
  where
    function inst = block (instParams inst) (instBody inst)
    entry = block [a,b,s,i] root
    block names = go n (M.fromList (zip names [n-1,n-2..]))
      where n = length names
    -- Parameters are in argument order. A binding pushes at the front.
    go depth env (Block stmts result) =
      let atom (ANat x) = Literal x
          atom (AVar name) = Slot (depth - 1 - env M.! name)
          rhs (RAtom x) = atom x
          rhs (RFst x) = First (atom x)
          rhs (RSnd x) = Second (atom x)
          rhs (RPair x y) = Pair (atom x) (atom y)
          rhs (RPrim p x y) = Op p (atom x) (atom y)
          rhs (RIf c yes no) = Branch (atom c) (go depth env yes) (go depth env no)
          rhs (RCall j args _) = Call j (map atom args)
      in case stmts of
          [] -> atom result
          SLet name op : rest -> Bind (rhs op)
            (go (depth+1) (M.insert name depth env) (Block rest result))
          _ -> error "unexpected proof statement in erased program"

snapshot :: Image -> B.ByteString
snapshot = L.toStrict . encode

runImage :: B.ByteString -> Val -> Val
runImage = evaluate . decode . L.fromStrict

-- Tie the knot once for calls, including mutually recursive instances.
-- Evaluate arguments before entering the callee so they cannot retain
-- their caller's environment through a long sequence of tail calls.
interpreter :: IM.IntMap Expr -> Expr -> [Val] -> Val
interpreter bodies =
  let functions = IM.map run bodies
      run :: Expr -> [Val] -> Val
      run (Slot k) = (!! k)
      run (Literal n) = const (N n)
      run (First x) = fstV . run x
      run (Second x) = sndV . run x
      run (Pair x y) =
        let a = run x
            b = run y
        in \env -> pairV (a env) (b env)
      run (Op p x y) = primVal p . run (Pair x y)
      run (Bind x rest) =
        let value = run x
            next = run rest
        in \env -> let !v = value env in next (v:env)
      run (Branch c yes no) =
        let test = run c
            a = run yes
            b = run no
        in \env -> if isZero (test env) then b env else a env
      run (Call j args) =
        let call = functions IM.! j
            actuals = map run args
        in \env -> let !vs = arguments env actuals in call vs
      arguments _ [] = []
      arguments env (f:fs) =
        let !v = f env
            !vs = arguments env fs
        in v:vs
  in run

-- resolve numbers the four boundary parameters in this order.
boundarySlots :: (a,a) -> (a,a) -> [a]
boundarySlots (ns,ni) (s,i) = [ns,ni,s,i]

evaluate :: Image -> Val -> Val
evaluate (Image bodies root) =
  let step = interpreter bodies root
  in \input ->
    let sizes = fstV input
        values = sndV input
    in step (boundarySlots (fstV sizes,sndV sizes) (fstV values,sndV values))

-- Fix the input and share the entry block up to its first use of state.
-- Recursive calls run in the ordinary strict interpreter. Only the root
-- can see the four boundary slots. No intermediate values leave this closure.
data Prefix = Ready !Val | Await (Val -> Val)

resume :: Prefix -> Val -> Val
resume (Ready v) _ = v
resume (Await f) state = f state

prepareInput :: B.ByteString -> Val -> Val -> Val
prepareInput bytes input = runIdentity (prepareWith IS.empty (\_ _ -> id) bytes input)

-- Only interpret callers of nested targets through the memoizing path.
-- A target itself runs in the strict interpreter, so a recursive proof
-- retry belongs to the same lookup as the original call.
callers :: IM.IntMap Expr -> IS.IntSet -> IS.IntSet
callers bodies targets = visit targets (IS.toList targets)
  where
    incoming = IM.foldlWithKey' (\acc i body -> edges i body acc) IM.empty bodies
    -- Operands in a resolved block are atoms. Calls and branches occur
    -- only on the right of bindings.
    edges i (Bind x rest) = edges i x . edges i rest
    edges i (Branch _ a b) = edges i a . edges i b
    edges i (Call j _) = IM.insertWith (++) j [i]
    edges _ _ = id
    visit seen [] = seen
    visit seen (j:js) =
      let more = IS.difference (IS.fromList (IM.findWithDefault [] j incoming)) seen
      in visit (IS.union seen more) (IS.toList more ++ js)

-- The memoizer receives entry-block calls and selected nested calls.
-- On a hit the supplied computation, including child lookups, is skipped.
prepareWith :: Monad m => IS.IntSet -> (Int -> [Val] -> m Val -> m Val)
            -> B.ByteString -> Val -> m (Val -> Val)
prepareWith nested memo bytes =
  let Image bodies root = decode (L.fromStrict bytes)
      run = interpreter bodies
      routes = callers bodies nested
      values env s = map (\v -> resume v s) env
      prefix top env (Bind x rest) = do
        value <- prefix top env x
        case value of
          Ready v -> prefix top (Ready v:env) rest
          Await f -> pure (Await (\s -> let !v = f s in run rest (v:values env s)))
      prefix top env (Branch c yes no) = do
        test <- prefix top env c
        case test of
          Ready v -> prefix top env (if isZero v then no else yes)
          Await f -> pure (Await (\s -> run (if isZero (f s) then no else yes) (values env s)))
      prefix top env expr
        | all (known env) (operands expr) =
            let fixed = values env zeroV
                answer = run expr fixed
            in case expr of
              Call j args ->
                let actuals = map (\a -> run a fixed) args
                    target = IS.member j nested
                    compute
                      | not target && IS.member j routes =
                          (\result -> resume result zeroV) <$> prefix False (map Ready actuals) (bodies IM.! j)
                      | otherwise = pure answer
                    apply = if top || target then memo j actuals else id
                in Ready <$> apply compute
              _ -> pure (Ready answer)
        | otherwise = pure (Await (\s -> run expr (values env s)))
      known env (Slot k) = case env !! k of
        Ready _ -> True
        Await _ -> False
      known _ (Literal _) = True
      known _ _ = False
      operands (Pair a b) = [a,b]
      operands (Op _ a b) = [a,b]
      operands (First x) = [x]
      operands (Second x) = [x]
      operands (Call _ xs) = xs
      operands x = [x]
      slots input = boundarySlots (Await (N . nodeCount),Ready (N (nodeCount input)))
                                  (Await id,Ready input)
  in \input -> resume <$> prefix True (slots input) root
