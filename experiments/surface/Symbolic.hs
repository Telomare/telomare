-- Symbolic evaluation shared by provider law and representation checks.
module Symbolic (Formula(..), Value(..), Values, asBool, observe, constants,
                 evaluate, bindings, define, stored) where

import Control.Monad (foldM, unless)
import Data.List (find, nub)
import qualified Data.Set as Set
import Families (Source(..))
import Surface.Syntax
import SyntaxStudy (studyPrelude)

-- Positive Boolean conjunctions have a canonical form. An observation
-- retains the order of its arguments. A repeated call is one atom.
type Test = [String]
data Formula = Never | All (Set.Set Test) deriving (Eq,Show)

conjoin :: Formula -> Formula -> Formula
conjoin (All a) (All b) = All (Set.union a b)
conjoin _ _ = Never

data Value = Boolean Formula | Field String | Pair Value Value | Tag String Value
           | Stored String [Value]
           | Literal | Opaque | Function (Value -> Either String Value)
type Values = [(String,Value)]

-- Record the selected branch and the ordered arguments it received.
stored :: (String,Int) -> (String,Value)
stored (name,n) = (name,collect n [])
  where
    collect 0 args = Stored name (reverse args)
    collect count args = Function (\x -> Right (collect (count-1) (x:args)))

truth :: Bool -> Value
truth b = Boolean (if b then All Set.empty else Never)

asBool :: Value -> Either String Formula
asBool (Boolean b) = Right b
asBool _ = Left "expected a Boolean result"

observe :: Int -> [String] -> Value
observe 0 xs = Boolean (All (Set.singleton (reverse xs)))
observe n xs = Function $ \v -> case v of
  Field x -> Right (observe (n-1) (x:xs))
  _ -> Left "predicate argument outside the abstract field domain"

match :: Pat -> Value -> Maybe Values
match PWild _ = Just []
match (PVar _ x) v = Just [(x,v)]
match (PPair p q) (Pair a b) = (++) <$> match p a <*> match q b
match (PCon _ name [p]) (Tag tag x) | name == tag = match p x
match (PCon _ name ps) (Stored c xs) | name == c && length ps == length xs =
  concat <$> sequence (zipWith match ps xs)
match _ _ = Nothing

-- Execute the lowered description, provider and actual library clauses.
-- Only a known tag or pair can select a pattern. A symbolic predicate
-- result may occur in a conjunction but cannot select a constructor.
evaluate :: Values -> Expr -> Either String Value
evaluate env = go
  where
    go (EVar _ x) = maybe (Left ("unavailable binding " ++ x)) Right (lookup x env)
    go (EApp f x) = do
      fn <- go f
      case fn of
        Function k -> go x >>= k
        _ -> Left "expected an operation"
    go (EIf _ a b (ENat 0)) = do
      x <- go a >>= asBool
      y <- go b >>= asBool
      pure (Boolean (conjoin x y))
    go (EPair x y) = Pair <$> go x <*> go y
    go (ENat _) = Right Literal
    go _ = Left "expression outside the conjunction fragment"

define :: Values -> Def -> Either String Values
define env def = do
  v <- collect (defArity def) []
  pure ((defName def,v):env)
  where
    collect 0 args = clauses (reverse args) (defClauses def)
    collect n args = pure (Function (\x -> collect (n-1) (x:args)))
    clauses _ [] = Left ("uncovered argument to " ++ defName def)
    clauses args (Clause _ ps body:rest) = case sequence (zipWith match ps args) of
      Nothing -> clauses args rest
      Just locals -> do
        let names = map fst (concat locals)
        unless (names == nub names) (Left "repeated pattern variable")
        evaluate (concat locals ++ env) body

constants :: Values
constants = [("True",truth True),("False",truth False)]

-- Library functions precede the nullary derive binding at evaluation time.
-- Provider equations are already checked in dependency order.
bindings :: Maybe (String,Source) -> Module -> Either String Values
bindings supply provider = do
  let tags = [(t,Function (Right . Tag t)) | t <- ["L","R"]]
      allowed d = notElem (defName d) ["derive","True","False","L","R"]
  unless (all allowed (modDefs provider)) (Left "unsupported provider shadowing")
  operations <- case supply of
    Nothing -> pure []
    Just (export,Source library _) -> do
      pre <- studyPrelude
      derive <- maybe (Left "missing derive") Right (find ((== "derive") . defName) (modDefs pre))
      let ds = modDefs library
      unless (null (modImports library) && null (modData library) && all allowed ds &&
              all ((/= export) . defName) (modDefs provider)) $
        Left "unsupported imports or shadowing"
      base <- define (tags ++ constants) derive
      functions <- foldM define base (filter ((>0) . defArity) ds)
      imported <- foldM define functions (filter ((==0) . defArity) ds)
      pure (filter ((== export) . fst) imported)
  foldM define (operations ++ tags ++ constants) (modDefs provider)
