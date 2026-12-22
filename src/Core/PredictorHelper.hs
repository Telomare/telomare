{-# LANGUAGE TemplateHaskell #-}
-- | Compile fixed, loop-free predictor helpers when building the interpreter.
-- Use the same Core definitions as the portable report. Graph lowering
-- removes the projection chains introduced by let bindings and recovers
-- conditionals, leaving shared values and a single evaluation of each test.
module Core.PredictorHelper (helper, helpersFor) where

import Control.Monad (unless)
import Language.Haskell.TH

import qualified Backend.Arena.Graph as G
import Core.Library (Prim(..), primVal)
import Core.Term (Term)
import Core.Value

helpersFor :: [Term] -> Q Exp
helpersFor = listE . map helper

helper :: Term -> Q Exp
helper term = do
  let graph = G.lowerTerm term
  unless (G.valid graph) (fail "invalid predictor helper graph")
  lamE [varP (name 0)] (block graph)
  where
    -- Graph references are unique across all branches. Reference 0
    -- is the input. All names are bound within this closed expression.
    name :: Int -> Name
    name i = mkName ("slot" ++ show i)
    ref = varE . name
    block :: G.Graph -> Q Exp
    block (G.Block ops result) = letE (map binding ops) (ref result)
    binding (i,op) = valD (varP (name i)) (normalB (emit op)) []
    emit (G.Choose c l r) = [| if isZero $(ref c) then $(block l) else $(block r) |]
    emit (G.Simple op) = case op of
      G.Const -> [| zeroV |]
      G.LeftOf a -> [| fstV $(ref a) |]
      G.RightOf a -> [| sndV $(ref a) |]
      G.Cons a b -> [| pairV $(ref a) $(ref b) |]
      G.Apply PAdd a -> [| primVal PAdd $(ref a) |]
      G.Apply PLt a -> [| primVal PLt $(ref a) |]
      G.Apply p _ -> fail ("unsupported predictor helper primitive " ++ show p)
    emit G.Loop{} = fail "unexpected loop in predictor helper"
