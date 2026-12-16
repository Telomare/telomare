-- A strict interpretation of the study fragment. Keep effects of
-- evaluating arguments and guards even when their results are discarded.
module CallTrace (Value(..), Env, runTrace, invoke, apply, evaluate,
                  base, definitions, library, record, same) where

import Control.Monad (foldM, unless)
import Control.Monad.State.Strict (StateT, runStateT, modify', lift)
import Data.List (find, nub)
import Families (Source(..))
import Surface.Syntax
import SyntaxStudy (studyPrelude)

data Value = Mark String | Bit Bool | Pair Value Value | Tag String Value
           | Function (Value -> Trace Value)
type Env = [(String,Value)]
type Trace = StateT [String] (Either String)

runTrace :: Trace a -> Either String (a,[String])
runTrace action = do
  (value,calls) <- runStateT action []
  pure (value,reverse calls)

record :: String -> Trace ()
record name = modify' (name:)

same :: Value -> Value -> Bool
same (Mark a) (Mark b) = a == b
same (Bit a) (Bit b) = a == b
same (Pair a b) (Pair c d) = same a c && same b d
same (Tag t x) (Tag u y) = t == u && same x y
same _ _ = False

base :: Env
base = [("True",Bit True),("False",Bit False)] ++
       [(tag,Function (pure . Tag tag)) | tag <- ["L","R"]]

reject :: String -> Trace a
reject = lift . Left

get :: Env -> String -> Trace Value
get env name = maybe (reject ("missing binding " ++ name)) pure (lookup name env)

apply :: Value -> [Value] -> Trace Value
apply = foldM step
  where
    step (Function f) x = f x
    step _ _ = reject "expected an operation"

invoke :: Env -> String -> [Value] -> Trace Value
invoke env name args = get env name >>= flip apply args

evaluate :: Env -> Expr -> Trace Value
evaluate env = go
  where
    go (EVar _ x) = get env x
    go (EApp f x) = do
      op <- go f
      arg <- go x
      apply op [arg]
    go (EPair x y) = Pair <$> go x <*> go y
    go (ENat n) | n <= 1 = pure (Bit (n == 1))
                | otherwise = pure (Mark (show n))
    go (EIf _ c t e) = do
      v <- go c
      case v of
        Bit b -> go (if b then t else e)
        _ -> reject "cannot branch on an opaque value"
    go (ELet _ ds e) = definitions env ds >>= flip evaluate e
    go _ = reject "unsupported expression in call trace"

match :: Pat -> Value -> Maybe Env
match PWild _ = Just []
match (PVar _ x) v = Just [(x,v)]
match (PPair p q) (Pair x y) = (++) <$> match p x <*> match q y
match (PCon _ c [p]) (Tag tag x) | c == tag = match p x
match _ _ = Nothing

definitions :: Env -> [Def] -> Trace Env
definitions = foldM define
  where
    define env d = do
      value <- collect (defArity d) []
      pure ((defName d,value):env)
      where
        collect 0 args = select (reverse args) (defClauses d)
        collect n args = pure (Function (\x -> collect (n-1) (x:args)))
        select _ [] = reject ("uncovered argument to " ++ defName d)
        select args (Clause _ pats body:rest)
          | length args /= length pats = reject "inconsistent arity"
          | otherwise = case sequence (zipWith match pats args) of
              Nothing -> select args rest
              Just bindings -> do
                let local = concat bindings
                    names = map fst local
                unless (names == nub names) (reject "repeated pattern variable")
                evaluate (local ++ env) body

-- Use the actual prelude definition of derive and the same declaration
-- order as the law evaluator. Only the checked export escapes.
library :: Source -> String -> Trace Env
library (Source m _) name = do
  pre <- lift studyPrelude
  derive <- maybe (reject "missing derive") pure (find ((== "derive") . defName) (modDefs pre))
  let ds = modDefs m
      names = map defName ds
  unless (null (modImports m) && null (modData m) && names == nub names &&
          all (\x -> notElem x ("derive":map fst base)) names) (reject "unsupported library scope")
  env <- definitions base (derive : filter ((>0) . defArity) ds ++ filter ((==0) . defArity) ds)
  result <- get env name
  pure [(name,result)]
