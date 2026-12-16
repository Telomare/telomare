-- Compile a proved equation in one caller. Selection is static and the
-- resource promise is scoped to an explicitly enumerated finite domain.
module Rewrite (Side(..), Offer, compileOffer, alternative, Policy(..),
                Assessment, assess, assessStream, profiles, select, Plan, side, step, report) where

import Control.Monad (forM_, unless)
import Core.Cost (Cost(..), Model)
import Core.Eval (evalWith)
import Core.Report
import Core.Term (Term)
import Core.Value (Val(..), nodeCount, pairV, zeroV, fstV)
import Data.List (minimumBy)
import qualified Data.Map as Map
import Data.Ord (comparing)
import Induction
import Surface.Compile
import Surface.Syntax
import SyntaxStudy

data Side = Lhs | Rhs deriving (Eq,Show)
data Offer = Offer Side Compiled (Either String Compiled)

opposite :: Side -> Side
opposite Lhs = Rhs
opposite Rhs = Lhs

-- An ill-formed source is a compile error. A failed alternative merely
-- removes that option. In particular we cannot erase source obligations
-- by rewriting before the ordinary compiler has checked them.
compileOffer :: Proof -> Decl -> Side -> Module -> Either String Offer
compileOffer proof decl original host = do
  unless (length (counts proof) == 1) (Left "expected one proved equation")
  unless (all ((/= "offer") . defName) (modDefs host)) (Left "shadowed offer")
  modules <- instantiate proof (Ordinary decl)
  pre <- studyPrelude
  let name Lhs = "law1Left"
      name Rhs = "law1Right"
      compile which = do
        let def = binding "offer" [] (var (name which))
            m = host {modDefs = def : modDefs host}
        compileLoaded (Loaded pre (Map.fromList (("Host",m):modules)) "Host")
  source <- compile original
  pure (Offer original source (compile (opposite original)))

alternative :: Offer -> Either String ()
alternative (Offer _ _ candidate) = () <$ candidate

-- Only this module constructs plans. Replacing the step necessarily
-- replaces the predictor, even if both steps have identical answers.
data Plan = Plan Side Model Term

side :: Plan -> Side
side (Plan which _ _) = which

step :: Plan -> Term
step (Plan _ _ t) = t

report :: Plan -> Predictor
report (Plan _ model t) = predictor model Standard t

data Policy = Preserve | Ceiling Cost deriving Show

type Profile = (Plan,[Cost])
data Assessment = Assessment Profile (Maybe Profile)

profiles :: Assessment -> [Profile]
profiles (Assessment src alt) = src : maybe [] (:[]) alt

boundary :: (Val,Val) -> Val
boundary (s,i) = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

-- Prove the finite state invariant by exhaustion. This guards the
-- scope of the budget, including the initial call and every successor.
assessStream :: Model -> [Val] -> [Val] -> Offer -> Either String Assessment
assessStream model states inputs offer@(Offer _ source candidate) = do
  unless (elem zeroV states) (Left "missing initial state")
  let domain = [(s,i) | s <- states, i <- inputs]
      run c = evalWith True (cStep c) . boundary
      before = run source
      after = run <$> candidate
  forM_ domain $ \x -> do
    let result = before x
    unless (elem (fstV result) states) (Left "successor outside caller domain")
    case after of
      Left _ -> pure ()
      Right alternativeStep -> unless (alternativeStep x == result) (Left "different step result")
  assess model domain offer

-- The host supplies states and inputs, never guessed sizes. Evaluate
-- the generated cost term before its optional simplification pass.
assess :: Model -> [(Val,Val)] -> Offer -> Either String Assessment
assess model inputs (Offer original source candidate) = do
  unless (not (null inputs)) (Left "empty caller domain")
  let arguments = map boundary inputs
      profile which compiled = do
        let plan = Plan which model (cStep compiled)
            predict = evalWith True (reportTerm model Standard (step plan))
            bound x = do
              r <- decodeReport Standard (predict x)
              maybe (Left "missing cost field") Right
                (Cost <$> lookupBound "time" r <*> lookupBound "space" r)
        costs <- mapM bound arguments
        pure (plan,costs)
  before <- profile original source
  after <- case candidate of
    Left _ -> pure Nothing
    Right c -> Just <$> profile (opposite original) c
  pure (Assessment before after)

fits :: Cost -> Cost -> Bool
fits (Cost t s) (Cost limit peak) = t <= limit && s <= peak

-- Compare reports only under the same model, schema and input domain.
-- A ceiling is a caller commitment. Ranking by worst reported time and
-- then space is just the experiment's preference, with ties favoring source.
select :: Policy -> Assessment -> Either String Plan
select Preserve (Assessment (src,old) alt) = case alt of
  Just (plan,new) | and (zipWith fits new old) && new /= old -> Right plan
  _ -> Right src
select (Ceiling limit) assessment =
  let feasible = filter (all (flip fits limit) . snd) (profiles assessment)
      worst = foldl' (\(t,s) c -> (max t (costTime c),max s (costSpace c))) (0,0) . snd
  in case feasible of
    [] -> Left "no implementation meets both bounds"
    xs -> Right (fst (minimumBy (comparing worst) xs))
