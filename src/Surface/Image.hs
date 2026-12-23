{-# LANGUAGE DeriveAnyClass #-}
-- A compact representation of the seed's erased IR for verified
-- programs. Resolve names once when building the CLI. Only decode images produced by snapshot.
module Surface.Image (Compiled, fromVerified, cIR, cErased, cWarnings,
                      snapshot, runImage, prepare) where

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
import qualified Surface.ProofCache as Proof
import Surface.IR

data Image = Image (IM.IntMap Expr) Expr deriving (Generic, Binary)
data Expr = Slot !Int | Literal !Natural | Bind Expr Expr
          | Pair Expr Expr | First Expr | Second Expr | Op Prim Expr Expr
          | Branch Expr Expr Expr | Call !Int [Expr]
  deriving (Generic, Binary)

-- Share both lexical slot resolution and the recursive evaluator across
-- records. Only the bundled compiler and test cache need serialization.
data Compiled = Compiled Program [String] Image (Val -> Val)

cIR :: Compiled -> Program
cIR (Compiled program _ _ _) = program

cWarnings :: Compiled -> [String]
cWarnings (Compiled _ warnings _ _) = warnings

prepare :: Compiled -> Val -> Val
prepare (Compiled _ _ _ step) = step

fromVerified :: Proof.VerifiedProgram -> [String] -> Compiled
fromVerified checked warnings = Compiled prog warnings code (evaluate code)
  where
    prog = Proof.verifiedIR checked
    code = resolve (executable prog)

cErased :: Compiled -> Program
cErased = executable . cIR

snapshot :: Compiled -> B.ByteString
snapshot (Compiled _ _ image _) = L.toStrict (encode image)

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

-- Tie the knot once for calls, including mutually recursive instances.
-- Evaluate arguments before entering the callee so they cannot retain
-- their caller's environment through a long sequence of tail calls.
runImage :: B.ByteString -> Val -> Val
runImage = evaluate . decode . L.fromStrict

evaluate :: Image -> Val -> Val
evaluate (Image bodies root) =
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
      step = run root
  in \input ->
    let sizes = fstV input
        values = sndV input
    in step [fstV sizes, sndV sizes, fstV values, sndV values]
