-- | Infer a candidate from concrete observations, then verify all four
-- handlers at independent abstract component domains. Probing is disposable.
module Surface.Typed.Family (derive, operation) where

import Control.Monad (unless, zipWithM_)
import Control.Monad.State.Strict (runState, state)
import Data.List (nub)
import Surface.Typed.Types

operation :: Type -> Type
operation k = T "@derive" [k]

derive :: Maybe Type -> [Infer Type] -> Infer Type
derive signature handlers = do
  family <- case signature of
    Just k -> pure k
    Nothing -> scoped $ do
      u <- fresh
      p <- fresh
      s <- fresh
      -- Compare the same operation at 1, (1,1) and 1+1.
      check [u,u ~> u ~> p,u ~> u ~> s,text ~> u ~> u]
      basic <- mapM resolve [u,p,s] >>= recover
      let (loose,n) = runState (number basic) 0
      fields <- mapM (const fresh) [1..n]
      check (algebra loose fields fields)
      solved <- mapM resolve fields
      let classes = zip (nub solved) (map Slot [0..])
          slot i = maybe (Slot i) id (lookup (solved !! i) classes)
      pure (slots slot loose)
  let ids = indices family
      verify (T "->" [a,b]) = value a >> verify b
      verify t = value t
  case family of
    T "->" _ -> verify family
    _ -> reject "a derived operation must take at least one data argument"
  unless (ids == [0..length ids-1]) (reject "invalid operation indices")
  left <- mapM (const rigid) ids
  right <- mapM (const rigid) ids
  check (algebra family left right)
  pure (operation family)
  where
    check wanted = zipWithM_ (\impl t -> impl >>= unify t) handlers wanted
    number (Slot _) = state (\i -> (Slot i,i+1))
    number (T f ts) = T f <$> mapM number ts
    number t = pure t

algebra :: Type -> [Type] -> [Type] -> [Type]
algebra k l r = [atUnit,binary pair,binary plus,text ~> left ~> left]
  where
    atUnit = slots (const unit) k
    left = slots (l !!) k
    right = slots (r !!) k
    binary f = left ~> right ~> slots (\i -> f (l !! i) (r !! i)) k

recover :: [Type] -> Infer Type
recover ts = case nub [(n,length xs) | T n xs <- ts] of
  _:_:_ -> pure (Slot 0)
  [(name,arity)] | length rows == length ts ->
    T name <$> mapM (\i -> recover (map (!! i) rows)) [0..arity-1]
  _ -> reject ("ambiguous structural operation, give the derive binding a signature. Observed "
               ++ unwords (map display ts))
  where rows = [args | T _ args <- ts]
