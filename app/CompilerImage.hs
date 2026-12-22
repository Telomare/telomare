{-# LANGUAGE DeriveAnyClass #-}
-- A compact representation of the seed's erased IR for the bundled
-- BuildMain. Resolve names once when building the CLI. Only the static
-- image in that binary is decoded, never a file from a project.
module CompilerImage (snapshot, runImage) where

import Data.Binary (Binary, decode, encode)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L
import qualified Data.IntMap as IM
import qualified Data.Map.Strict as M
import GHC.Generics (Generic)
import Numeric.Natural (Natural)

import Core.Library (Prim, primVal)
import Core.Value
import Surface.Compile (Compiled, cErased)
import Surface.IR

data Image = Image (IM.IntMap Expr) Expr deriving (Generic, Binary)
data Expr = Slot !Int | Literal !Natural | Bind Expr Expr
          | Pair Expr Expr | First Expr | Second Expr | Op Prim Expr Expr
          | Branch Expr Expr Expr | Call !Int [Expr]
  deriving (Generic, Binary)

snapshot :: Compiled -> B.ByteString
snapshot compiled = L.toStrict (encode (Image (IM.map function insts) entry))
  where
    Program insts root (a,b,s,i) _ = cErased compiled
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
          rhs (RCall j args _ _) = Call j (map atom args)
      in case stmts of
          [] -> atom result
          SLet name op : rest -> Bind (rhs op)
            (go (depth+1) (M.insert name depth env) (Block rest result))
          _ -> error "unexpected proof statement in erased BuildMain"

-- Tie the knot once for calls, including mutually recursive instances.
-- Evaluate arguments before entering the callee so they cannot retain
-- their caller's environment through a long sequence of tail calls.
runImage :: B.ByteString -> Val -> Val
runImage bytes =
  let Image bodies root = decode (L.fromStrict bytes)
      functions = IM.map run bodies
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
