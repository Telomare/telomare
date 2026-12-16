-- Safety of an observation using only the public order and the
-- necessary conditions on each answer. No concrete callback runs here.
module Answers (check, checkPermissions) where

import Control.Monad (unless)
import Data.List (nub, sort)
import qualified Data.Map as Map
import Data.Maybe (mapMaybe)
import Families (bool)
import Guarded (matchFields, typed)
import OrderLaw (Ordered, Path(..), observations)
import Permissions (Permissions, Rule(..), requirements)
import PublicLaw (Law, arity, equation)
import Sealing (Public, enter)
import Success (Contract, answerTest, domainTest, predicateName)
import Surface.Compile (Loaded(..), compileLoaded)
import Surface.Syntax
import SyntaxStudy (binding, call, studyPrelude, var)
import Unify (Ty(..), nat)

-- Reconstruct the common prefixes of checked paths. At a question, a
-- permitted True and a permitted False impose independent obligations.
-- Pairing checks both. A rejected edge stops only its own continuation.
branches :: String -> Pos -> [Path] -> Either String Expr
branches name pos paths = go "" [calls | Path calls _ <- paths]
  where
    go _ [] = Left "missing ordered paths"
    go _ ([]:rest) | all null rest = pure (ENat 1)
    go history rows@(((q,_):_):_) | all (starts q) rows = do
      let label = history ++ unwords (name:q)
          at = pos {posFile = posFile pos ++ " [" ++ label ++ "]"}
          edge b = case [xs | ((_,answer):xs) <- rows, answer == b] of
            [] -> pure (ENat 0)
            tails -> do
              next <- go (label ++ " = " ++ show b ++ ", ") tails
              let args = map (var . field) q ++ [ENat (if b then 1 else 0)]
              pure (EIf at (foldl EApp (EVar at name) args) next (ENat 0))
      EPair <$> edge True <*> edge False
    go _ _ = Left "inconsistent ordered paths"
    starts q ((x,_):_) = q == x
    starts _ [] = False

field :: String -> String
field = ("@field." ++)

-- The proof host ranges over arbitrary natural inputs and discards
-- the meaning of the result. Only the original program computes it.
host :: [String] -> Module
host names = Module [(pos,"Client")] [] [step]
  where
    pos = Pos "<inputs>" 1 1
    input = foldr1 PPair (map (PVar pos) names)
    arg = PPair PWild (PPair PWild input)
    run x e = EIf pos (call "Nat" [var x]) e (ENat 0)
    body = foldr run (call "trial" (map var names)) names
    step = Def "step" pos [Clause pos [arg] (EPair (ENat 0) body),
                           Clause pos [PWild] (EPair (ENat 0) (ENat 0))] Nothing Nothing

-- An earlier answer is usable only on legal inputs. In a proof about
-- unordered guards we cannot assume a particular order among them.
-- Test the domain explicitly before consulting each answer fact.
permissions :: String -> Pos -> [Rule] -> Either String Expr
permissions name pos rules = pure (foldr (EPair . prove) (ENat 0) rules)
  where
    args = map (var . field)
    prove (Allow facts q) =
      let site = pos {posFile = posFile pos ++ " [" ++ unwords (name:q) ++ "]"}
          -- Only the target's precondition matters. Its answer is unused.
          target = foldl EApp (EVar site name) (args q ++ [ENat 1])
      in foldr assume target facts
    assume (q,b) rest =
      let legal = call "@domain" (args q)
          possible = call name (args q ++ [ENat (if b then 1 else 0)])
      in EIf pos legal (EIf pos possible rest (ENat 0)) (ENat 0)

check :: (String,Ordered) -> (String,Contract) -> Module -> Either String ()
check (owner,ordered) = verify branches owner (observations ordered)

checkPermissions :: (String,Permissions) -> (String,Contract) -> Module -> Either String ()
checkPermissions (owner,policy) = verify permissions owner (requirements policy)

verify :: (String -> Pos -> a -> Either String Expr) -> String -> (Public,[(Law,a)])
       -> (String,Contract) -> Module -> Either String ()
verify build owner (api,laws) (policy,contract) (Module imports [] [Def "trial" site [clause] Nothing Nothing]) = do
  let public = map fst (enter (Rigid 0) api)
      name = predicateName contract
      names = [x | PVar _ x <- clPats clause]
      local = name:"trial":names
  unless (owner /= policy && sort (map snd imports) == sort [owner,policy])
    (Left "expected the observer and predicate imports")
  unless (not (null names) && length names == length (clPats clause) &&
          local == nub local && notElem "mod" public && all (flip notElem ("mod":public)) local)
    (Left "invalid or shadowed trial parameters")
  (body,wrap) <- case clBody clause of
    EIf p cond yes no@(EVar _ k) | elem k ["True","False"] -> do
      typed names bool cond
      pure (yes,\proof -> EIf p cond proof no)
    expr -> pure (expr,id)
  let match (law,paths) = do
        (at,EVar _ f,fields) <- matchFields body law
        if f == name then Just (at,fields,law,paths) else Nothing
  (at,fields,law,paths) <- case mapMaybe match laws of
    [found] -> Right found
    [] -> Left "no matching ordered equation"
    _ -> Left "ambiguous ordered equation"
  count <- arity api law
  unless (count == 2) (Left "expected a binary predicate")
  let (pos,_,_,_) = equation law
      (formals,values) = unzip fields
  mapM_ (typed names nat) values
  tree <- build name pos paths
  prelude <- studyPrelude
  let helper = (binding "@paths" (map field formals) tree) {defPos = pos}
      -- Preserve strict evaluation of every builder argument, even if
      -- its corresponding callback will be skipped.
      use = wrap (foldl EApp (EVar at "@paths") values)
      trial = Def "trial" site [clause {clBody = use}] Nothing Nothing
      client = Module [] [] [domainTest contract,answerTest contract,helper,trial]
      modules = Map.fromList [("Client",client),("Host",host names)]
  () <$ compileLoaded (Loaded prelude modules "Host")
verify _ _ _ _ _ = Left "expected one trial"
