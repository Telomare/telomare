-- | Recover structural descent from the control flow of a specialized body.
-- A projection identifies a value even on zero. Only the facts in scope at
-- a call can certify that every edge in its path is a real child edge.
module Surface.Descent (recoverDescent) where

import Control.Applicative ((<|>))
import Data.List (inits)
import qualified Data.Map.Strict as M

import Surface.IR

data Value
  = Projection Origin
  | Test Origin Bool  -- True if the nonzero arm means the source is a pair
  | Literal Bool      -- only its truth value is known here
  | Unknown
  deriving Eq

data Scope = Scope
  { values :: M.Map Name Value
  , sources :: M.Map Origin Atom
  , facts :: M.Map Origin Bool
  }

recoverDescent :: Inst -> Inst
recoverDescent inst = inst { instBody = fst (block initial (instBody inst)) }
  where
    initial = foldr (uncurry bind) (Scope M.empty M.empty M.empty)
      [ (x, Projection (i,[])) | (i,x) <- zip [0..] (instParams inst) ]

bind :: Name -> Value -> Scope -> Scope
bind x v env = env { values = M.insert x v (values env), sources = src }
  where
    src = case v of
      Projection o -> M.insertWith (flip const) o (AVar x) (sources env)
      _ -> sources env

value :: Scope -> Atom -> Value
value _ (ANat n) = Literal (n /= 0)
value env (AVar x) = M.findWithDefault Unknown x (values env)

-- A nonzero projection proves that every ancestor is a pair too, since
-- both projections of zero are zero. An empty result says nothing about
-- its ancestors.
assume :: Scope -> Origin -> Bool -> Scope
assume env o@(i,p) yes = env { facts = known }
  where
    known | yes = foldr (\q -> M.insert (i,q) True) (facts env) (inits p)
          | otherwise = M.insert o False (facts env)

-- The parent must be a pair. The child itself can be zero.
origin :: Scope -> Atom -> Maybe Origin
origin env a = case value env a of
  Projection o@(i,p) | null p || M.lookup (i,init p) (facts env) == Just True -> Just o
  _ -> Nothing

-- Only the result of an arm can escape its scope. In particular, neither
-- proof blocks nor earlier conditionals contribute facts to later calls.
block :: Scope -> Block -> (Block, Value)
block env (Block ss r) = go env ss
  where
    go scope [] = (Block [] r, value scope r)
    go scope (SLet x rhs : rest) =
      let result@(Block out a,v) = binding scope x rhs
          (Block more b,w) = go (bind x v scope) rest
          alias = [SLet x (RAtom a) | a /= AVar x]
      -- Returning the selected arm directly preserves tail calls.
      in if null rest && r == AVar x then result
         else (Block (out ++ alias ++ more) b,w)
    go scope (s:rest) =
      let check = fst . block scope
          stmt = case s of
            SOblig ob b -> SOblig ob (check b)
            SAssume b -> SAssume (check b)
            _ -> s
          (Block more a,v) = go scope rest
      in (Block (stmt:more) a,v)

emit :: Name -> Rhs -> Value -> (Block, Value)
emit x rhs v = (Block [SLet x rhs] (AVar x),v)

binding :: Scope -> Name -> Rhs -> (Block, Value)
binding env x rhs = case rhs of
  RAtom a -> keep (value env a)
  RFst a -> project False a
  RSnd a -> project True a
  RIf c t f -> branch env x c t f
  RCall g args os fuel ->
    let recover a old = old <|> origin env a
    in emit x (RCall g args (zipWith recover args os) fuel) Unknown
  _ -> keep Unknown
  where
    keep = emit x rhs
    project side a = case value env a of
      Projection (i,p) ->
        let o = (i,p ++ [side])
            r = maybe rhs RAtom (M.lookup o (sources env))
        in emit x r (Projection o)
      _ -> keep Unknown

-- Normalize a Boolean guard back to the tested value when it is in scope.
-- Leave the computation of the Boolean in place for checks and data uses.
branch :: Scope -> Name -> Atom -> Block -> Block -> (Block, Value)
branch env x c t f = case value env c of
  Projection o -> test o True
  Test o positive -> test o positive
  Literal yes -> block env (if yes then t else f)
  Unknown -> combine c Nothing (block env t) (block env f)
  where
    test o positive =
      let full = block (assume env o True) (if positive then t else f)
          empty = block (assume env o False) (if positive then f else t)
      in case M.lookup o (facts env) of
        Just True -> full
        Just False -> empty
        Nothing -> case M.lookup o (sources env) of
          Just a -> combine a (Just (o,True)) full empty
          Nothing | positive -> combine c (Just (o,True)) full empty
                  | otherwise -> combine c (Just (o,False)) empty full
    combine a guard (yes,u) (no,v) = emit x (RIf a yes no) (join guard u v)

join :: Maybe (Origin,Bool) -> Value -> Value -> Value
join _ u v | u == v = u
join (Just (o,positive)) (Literal t) (Literal _) = Test o (t == positive)
join _ _ _ = Unknown
