-- | Choose one implementation for a single boundary or a whole finite
-- domain. All reports in a comparison use the same model, schema and
-- boundary order. Plan zero is always the source program.
module Core.Selection
  ( Ceilings, Decision(..), decide, boundary, forecast, forecastWith
  , Domain, parseDomain, certify, certifyWith ) where

import Control.Monad (unless, when)
import Data.Bifunctor (first)
import Data.Char (isSpace)
import Data.List (minimumBy, transpose)
import Data.Ord (comparing)
import qualified Data.Set as S
import Numeric.Natural (Natural)
import Core.Cost (Model)
import Core.Eval (evalWith, preparePredictor)
import Core.Report
import Core.Term (Term)
import Core.Value

type Ceilings = [(Field,Natural)]

data Decision = Decision
  { maxima :: [[(String,Natural)]]
  , frontier :: [Int]
  , selected :: Maybe Int
  } deriving (Eq,Show)

-- Dominance is pointwise. Two plans can have the same maxima but
-- trade places on different records. Never combine bounds from them.
decide :: Ceilings -> [[Report]] -> Either String Decision
decide caps rows@(original@(example:_):_) = do
  let names = map fst (fields example)
      shape reports = length reports == length original &&
                      all ((== names) . map fst . fields) reports
  unless (all shape rows) (Left "incompatible report profiles")
  unless (all ((`elem` names) . fieldName . fst) caps) (Left "ceiling missing from schema")
  let indexed = zip [0..] rows
      noWorse a b = and (zipWith (\x y -> x == y || improves y x) a b)
      dominates a b = a /= b && noWorse a b
      useful = [(i,r) | (i,r) <- indexed, not (any (\s -> dominates s r) rows)]
      worst = zip names . map maximum . transpose . map (map snd . fields)
      fits r = all (\(f,n) -> maybe False (<= n) (lookupBound (fieldName f) r)) caps
      allowed rs | null caps = noWorse rs original
                 | otherwise = all fits rs
      feasible = [(i,worst rs) | (i,rs) <- useful, allowed rs]
      winner = case feasible of
        [] -> Nothing
        _ -> Just (fst (minimumBy (comparing (map snd . snd)) feasible))
  pure (Decision (map worst rows) (map fst useful) winner)
decide _ _ = Left "empty report profile"

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)

forecast :: Model -> Schema -> Term -> Val -> Either String Report
forecast model layout = forecastWith . predictor model layout

forecastWith :: Predictor -> Val -> Either String Report
forecastWith p =
  let predict = preparePredictor p
  in predict `seq` (decodeReport (schema p) . predict)

-- One host value per line. Taking the full Cartesian product avoids
-- silently assuming that independent samples describe a closed stream.
data Domain = Domain (S.Set Val) (S.Set Val)

parseDomain :: String -> Either String Domain
parseDomain src = do
  let entries = [(i,dropWhile isSpace line) | (i,line) <- zip [1::Int ..] (lines src),
                  not (all isSpace line)]
      parse (i,line) = first (("domain line " ++ show i ++ ": ") ++) $
        case break isSpace line of
          ("state",v) -> Left <$> parseVal v
          ("input",v) -> Right <$> parseVal v
          _ -> Left "expected state VALUE or input VALUE"
  items <- mapM parse entries
  let states = S.fromList [s | Left s <- items]
      inputs = S.fromList [i | Right i <- items]
  unless (S.member zeroV states) (Left "domain must include initial state 0")
  when (S.null inputs) (Left "domain needs at least one input")
  pure (Domain states inputs)

-- Evaluate the published predictors and check closure under the original
-- step. Check complete results of alternatives too, including next state.
certify :: Model -> Schema -> Ceilings -> Domain -> [Term] -> Either String (Int,Decision)
certify model layout caps domain = certifyWith caps domain . map (predictStep model layout)

-- Recheck closure, agreement and ceilings for the current domain on every run.
certifyWith :: Ceilings -> Domain -> [PredictedStep] -> Either String (Int,Decision)
certifyWith caps (Domain states inputs) plans@(original:_) = do
  let (source,base) = stepPrediction original
      run = evalWith True source
      cases = [(x,run x) | s <- S.toList states, i <- S.toList inputs, let x = boundary s i]
      check (x,y) = unless (S.member (fstV y) states)
        (Left ("successor outside domain at " ++ showVal (sndV x) ++ ": " ++ showVal (fstV y)))
      profile (n,plan) = do
        let (t,p) = stepPrediction plan
        unless (predictionModel p == predictionModel base && schema p == schema base)
          (Left "incompatible predictors")
        let predict = forecastWith p
            execute = evalWith True t
        mapM (\(x,y) -> do
          when (n /= 0 && execute x /= y) (Left ("rewrite changed result at " ++ showVal (sndV x)))
          predict x) cases
  mapM_ check cases
  rows <- mapM profile (zip [0::Int ..] plans)
  decision <- decide caps rows
  pure (length cases,decision)
certifyWith _ _ [] = Left "no source plan"
