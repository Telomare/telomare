-- | Recognize unary traversal calls while the arguments still have names.
-- Lowering gives each top-level binding a unique name. Never open a loop
-- body or infer an equality by comparing only part of a machine.
module Surface.Traversal (Body(..), emit, equalities, calls, replaceMany) where

import qualified Data.Map.Strict as M
import Core.Build (E(..), compileE, optE)
import Core.Opt (simplify)
import Core.Term

data Body = Body [(String,Term)] E

emit :: Body -> Term
emit (Body env e) = simplify (compileE env (optE e))

type Calls = M.Map String (String,Term)

-- Ap loop ((0,x),x) is precisely the standalone machine applied to x.
-- This includes the unwind stack, callback and all fuel computations.
-- The position orders *all* outer bindings, including arguments produced
-- by non-traversal expressions. Extraction must never introduce a forward
-- reference, even if two values end up in the same equivalence class.
calls :: Body -> [(String,Maybe (String,Term))]
calls (Body _ e) = walk e
  where
    walk (Let result (Ap loop ((Z :& V x) :& V y)) rest)
      | x == y = (result,Just (x,simplify (Pair suc Id >>> loop))) : walk rest
    walk (Let name _ rest) = (name,Nothing) : walk rest
    walk _ = []

-- Single calls and adjacent pairs cover identity and map fusion. A
-- shared intermediate remains available to any other consumers.
paths :: Calls -> String -> [(String,Term)]
paths table result = case M.lookup result table of
  Nothing -> []
  Just (x,g) -> (x,g) : [(y,f >>> g) | Just (y,f) <- [M.lookup x table]]

-- Index complete result fields by their position and their sole argument.
-- Both state and input range over every tree. Size annotations, projections
-- of intermediate values and inputs to conditional branches do not qualify.
exposed :: Body -> M.Map (Term,Term) Term
exposed body@(Body env e) = M.fromList
  [ ((field,projection),f)
  | (field,V result) <- outputs e
  , (arg,f) <- (result,Id) : paths table result
  , Just projection <- [lookup arg env]
  , projection == (Snd >>> Fst) || projection == (Snd >>> Snd) ]
  where
    table = M.fromList [(v,call) | (v,Just call) <- calls body]
    outputs (Let x pair (V y)) | x == y = outputs pair
    outputs (Let _ _ rest) = outputs rest
    outputs (a :& b) = [(Fst,a),(Snd,b)]
    outputs _ = []

-- If two checked steps agree on every host boundary and the same field
-- on both sides is f(x) and g(x), choosing that raw argument arbitrarily
-- proves f = g on every Core value. No cancellation of a caller is used.
equalities :: Body -> Body -> [(Term,Term)]
equalities a b = filter (uncurry (/=)) $
  M.elems (M.intersectionWith (,) (exposed a) (exposed b))

replaceMany :: Body -> M.Map String (String,Term) -> Term
replaceMany (Body env e) matches = emit (Body env (walk e))
  where
    walk (Let x rhs rest) = Let x replacement (walk rest)
      where
        replacement = case M.lookup x matches of
          Nothing -> rhs
          Just (arg,Id) -> V arg
          Just (arg,target) -> Ap target (V arg)
    walk other = other
