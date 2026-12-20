-- Algebra for the length of a successful result. Unknown fields do not
-- contaminate the length of a pair if only its head is unknown.
module Lengths (equation) where

import qualified Data.IntMap as IM
import qualified Data.Map as M
import Data.Void (absurd)
import Core.Library (Prim(..))
import Surface.IR
import Surface.Linear
import Recursor

-- Try length(cursor,state) = B(state) + d * |cursor|. At a cell
-- represent d * |tail| by an independent variable q. All Previous
-- instructions use the same tail but may have different state.
equation :: Inst -> Rec -> Maybe Lin
equation f rec = do
  base <- eval (const absurd) (env zero) (emptyCase rec)
  let previous get args = do
        let changed = IM.fromList (zip (updates rec) args)
            slot j = maybe (Just (lvar j)) get (IM.lookup j changed)
        offset <- lsubst slot base
        pure (ladd offset q)
  step <- eval previous (env (ladd one (lvar k))) (cellCase rec)
  if step == base then pure base else do
    d <- isConst (lsub (lsub step base) q)
    if d >= 0 then pure (ladd base (lscale d (lvar k))) else Nothing
  where
    k = cursor rec
    q = lvar (-1)
    env size = M.fromList [(x,Just (if j == k then size else lvar j))
                          | (j,x) <- zip [0..] (instParams f)]

zero, one :: Lin
zero = lconst 0
one = lconst 1

type Size = Maybe Lin
type Env = M.Map Name Size

eval :: ((Atom -> Size) -> a -> Size) -> Env -> Body a -> Size
eval prev initial (Body steps result) = go initial steps
  where
    go env [] = atom env result
    go env (s:ss) =
      let get = atom env
          bind x v = go (M.insert x v env) ss
          sub = eval prev env
      in case s of
        Previous x args -> bind x (prev get args)
        Choose x c a b -> bind x $ case get c >>= isConst of
          Just 0 -> sub b
          Just _ -> sub a
          Nothing -> do
            y <- sub a
            z <- sub b
            if y == z then Just y else Nothing
        Plain (SLet x rhs) -> bind x $ case rhs of
          RAtom a -> get a
          RPair _ b -> ladd one <$> get b
          RSnd a -> get a >>= predecessor
          RPrim PMonus a (ANat 1) -> get a >>= predecessor
          RPrim PAdd a b -> ladd <$> get a <*> get b
          _ -> Nothing
        Plain (SUniversal x) -> bind x Nothing
        _ -> go env ss
    atom _ (ANat n) = Just (lconst (toInteger n))
    atom env (AVar x) = M.lookup x env >>= id
    -- The only nonconstant predecessor we need is that of a known
    -- cell. Check that subtracting one cannot truncate at zero.
    predecessor l
      | Just n <- isConst l = Just (lconst (max 0 (n-1)))
      | unsat [lscale (-1) l] = Just (lsub l one)
      | otherwise = Nothing
