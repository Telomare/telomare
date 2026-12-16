-- Infer a public callback contract from a private linear fuel invariant.
-- Clients receive only Contract, never a driver body or a fuel variable.
module CallbackLaw (Contract, infer, gap, permits) where

import Control.Monad (unless)
import Data.List (nub)
import Surface.Linear
import Surface.Syntax

-- For every current x, a client may call on y if
-- rank y + gap <= rank x. The rank operation is supplied at binding.
newtype Contract = Contract Integer deriving (Eq,Show)

gap :: Contract -> Integer
gap (Contract k) = k

permits :: Contract -> [Lin] -> Lin -> Lin -> Bool
permits (Contract k) facts parent child =
  entails facts (parent `lsub` (child `ladd` lconst k))

-- Each inequality denotes e >= 0 over naturals.
entails :: [Lin] -> Lin -> Bool
entails facts goal = unsat (negateRow goal : facts)

negateRow :: Lin -> Lin
negateRow goal = lconst (-1) `lsub` goal

require :: Bool -> String -> Either String ()
require ok msg = unless ok (Left msg)

-- The supported fuel bounds are a * rank x + b. No inspection of x.
data Bound = Bound Integer Integer

value :: Bound -> Lin -> Lin
value (Bound a b) r = lscale a r `ladd` lconst b

bound :: String -> String -> Expr -> Either String Bound
bound rank x = go
  where
    add (Bound a b) (Bound c d) = Bound (a+c) (b+d)
    go (ENat n) = pure (Bound 0 (toInteger n))
    go (EApp (EVar _ f) (EVar _ v)) | (f,v) == (rank,x) = pure (Bound 1 0)
    go (EApp (EApp (EVar _ "+") a) b) = add <$> go a <*> go b
    go (EPair (ENat 0) a) = add (Bound 0 1) <$> go a
    go _ = Left "unsupported rank expression or private capture"

-- At the handoff to visit we know fuel >= need(parent). The callback
-- needs fuel - depth >= need(child). Eliminate fuel at its least legal
-- value, then validate the resulting public condition in both directions.
project :: Bound -> Bound -> Integer -> Either String Contract
project need@(Bound slope _) entry depth = do
  require (depth > 0) "the callback must descend on a proper tail"
  require (slope > 0) "invariant supplies no decreasing rank"
  let parent = lvar 0
      child = lvar 1
      fuel = lvar 2
      minimumFuel = value need parent
      invariant = fuel `lsub` minimumFuel
      available n = n `lsub` lconst depth `lsub` value need child
      k = (depth + slope - 1) `div` slope
      public = parent `lsub` child `lsub` lconst k
  require (entails [] (value entry parent `lsub` minimumFuel)) "insufficient entry fuel"
  require (entails [invariant] (fuel `lsub` lconst depth)) "pattern may miss a legal input"
  require (entails [invariant,public] (available fuel)) "unsafe public condition"
  require (entails [available minimumFuel] public) "unnecessarily restrictive condition"
  pure (Contract k)

lookupDef :: Module -> String -> Either String Def
lookupDef m f = case filter ((== f) . defName) (modDefs m) of
  [d] -> pure d
  _ -> Left ("missing or ambiguous definition " ++ f)

distinct :: [String] -> Either String ()
distinct names = require (nub names == names) "shadowed driver binding"

-- Resolve the actual driver from the public wrapper. The fragment takes
-- rank, visit and the current input in that order. Header names are local.
infer :: String -> Module -> Either String Contract
infer name m = do
  wrapper <- lookupDef m name
  (driver,entry) <- case (defHeader wrapper,defSig wrapper,defClauses wrapper) of
    (Nothing,Nothing,[Clause _ [PVar _ r,PVar _ v,PVar _ x]
      (EApp (EApp (EApp (EApp (EVar _ f) (EVar _ r')) (EVar _ v')) initial) (EVar _ x'))]) -> do
        distinct [name,f,r,v,x]
        require ((r,v,x) == (r',v',x')) "entry changed a binding"
        e <- bound r x initial
        pure (f,e)
    _ -> Left "unsupported entry point"
  d <- lookupDef m driver
  need <- case (defHeader d,defSig d) of
    (Just (Header _ [PVar _ r,PVar _ v,PVar _ fuel,PVar _ x]
      (Just (EApp (EApp (EVar _ "<") low) (EVar _ high))) Nothing Nothing),Nothing) -> do
        distinct [r,v,fuel,x]
        require (fuel == high) "invariant must bound fuel"
        Bound a b <- bound r x low
        pure (Bound a (b+1))
    _ -> Left "expected a strict lower bound on fuel"
  case defClauses d of
    [Clause _ [PVar _ r,PVar _ v,pat,PVar _ x]
      (EApp (EApp (EVar _ visit) (EApp (EApp (EApp (EVar _ recur)
        (EVar _ rank)) (EVar _ step)) (EVar _ arg))) (EVar _ current))] -> do
        (depth,tailName) <- peel pat
        distinct [driver,r,v,tailName,x]
        require ((visit,recur,rank,step,arg,current) == (v,driver,r,v,tailName,x))
          "callback changed the driver, rank, step, tail or parent"
        project need entry depth
    _ -> Left "unsupported callback handoff"
  where
    peel (PPair PWild p) = do
      (n,y) <- peel p
      pure (n+1,y)
    peel (PVar _ y) = pure (0,y)
    peel _ = Left "expected a numeral tail"
