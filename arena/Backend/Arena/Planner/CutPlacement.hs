-- Share a whole guarded one-link count, never its unguarded traversal.
module Backend.Arena.Planner.CutPlacement (shareCuts) where

import Core.Build
import Core.Library (monusT)
import Core.Term (Term)
import qualified Data.Map.Strict as M

-- Compare complete expressions, including guards and all inputs.
-- Generated binders are globally unique. Ignore candidates that would
-- require looking through a binder.
data Key = Var String | Empty | Pair Key Key | First Key | Second Key
         | Test Key Key Key | Apply Term Key deriving (Eq,Ord)

structure :: E -> Maybe Key
structure (V n) = Just (Var n)
structure Z = Just Empty
structure (a :& b) = Pair <$> structure a <*> structure b
structure (Fs a) = First <$> structure a
structure (Sn a) = Second <$> structure a
structure (IfZ c a b) = Test <$> structure c <*> structure a <*> structure b
structure (Ap t a) = Apply t <$> structure a
structure _ = Nothing

shareCuts :: Term -> Bool -> E -> E
shareCuts helper extract = walk M.empty
  where
    key x@(IfZ (Z :& Z) _ (IfZ _ _ (Ap t (_ :& _ :& (Z :& Z) :& _))))
      | t == helper = structure x
    key _ = Nothing
    walk env x | Just k <- key x, Just name <- M.lookup k env = V name
    walk env (Let n a b)
      | Just k <- key a, M.notMember k env =
          Let n a (walk (M.insert k n env) b)
      | extract, Just (k,cut) <- strictCut env a =
          -- optE inlines this binding again if it has only one use.
          let name = "cut@" ++ n
          in Let name cut (walk (M.insert k name env) (Let n a b))
      | otherwise = Let n (walk env a) (walk env b)
    walk env (a :& b) = walk env a :& walk env b
    walk env (Fs a) = Fs (walk env a)
    walk env (Sn a) = Sn (walk env a)
    walk env (IfZ c a b) = IfZ (walk env c) (walk env a) (walk env b)
    walk env (Ap t a) = Ap t (walk env a)
    walk env (Loop f a (n,h)) = Loop (walk env f) (walk env a) (n,walk env h)
    walk _ x = x

    -- Left projection computes (parent nodes - 1) - right nodes.
    -- The subtraction always demands its right operand. Do not lift
    -- through arbitrary applications, conditionals or loop bodies.
    strictCut env (Ap t (Sn _ :& cut))
      | t == monusT, Just k <- key cut, M.notMember k env = Just (k,cut)
    strictCut _ _ = Nothing
