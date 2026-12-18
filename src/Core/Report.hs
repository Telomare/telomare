-- | Static report metadata (14.1). The versioned schema names identify
-- closed layouts, so every published layout has time and space exactly once.
module Core.Report
  ( parseModel, Schema(..), schemaName, parseSchema, Field(..), Usage(..), Layout(..), layout
  , fieldName, Report, decodeReport, lookupBound, fields, improves
  , Predictor, predictor, runtimePredictor, reportTerm, predictionModel, schema, predictionTerm
  , printPredictor, renderPredictor, parsePredictor
  , PredictedStep, predictStep, cachedPredictor, stepPrediction
  ) where

import Control.Monad (when)
import qualified Data.ByteString.Char8 as B
import Data.List (isPrefixOf)
import Numeric.Natural (Natural)

import Core.Content
import Core.Cost (Model(..), modelName)
import Core.CostProgram (costTerm, wrapper)
import Core.Opt (simplify)
import Core.Term
import Core.Text (Rendered(..), parseTerm, renderTerm)
import Core.Value

parseModel :: String -> Either String Model
parseModel name = case filter ((== name) . modelName) [Reference, Digits] of
  [m] -> Right m
  _ -> Left ("unknown cost model " ++ name)

data Schema = Standard | WithAllocation deriving (Eq, Show)

schemaName :: Schema -> String
schemaName Standard = "standard"
schemaName WithAllocation = "allocation"

parseSchema :: String -> Either String Schema
parseSchema name = case filter ((== name) . schemaName) [Standard, WithAllocation] of
  [s] -> Right s
  _ -> Left ("unknown report schema " ++ name)

data Field = Time | Space | Allocation deriving (Eq, Read, Show)

-- Bounds on the step alone. Add the shared inherited reserve to space
-- exactly once when comparing them with a report or ceiling.
data Usage = Usage { timeUnits, extraSpace, allocationUnits :: Natural }
  deriving (Eq,Show)

data Layout = Leaf Field | Branch Layout Layout deriving (Eq, Show)

layout :: Schema -> Layout
layout Standard = Branch (Leaf Time) (Leaf Space)
layout WithAllocation = Branch (Leaf Time) (Branch (Leaf Space) (Leaf Allocation))

fieldName :: Field -> String
fieldName Time = "time"
fieldName Space = "space"
fieldName Allocation = "allocation"

data Predictor = Predictor { predictionModel :: Model, schema :: Schema, predictionTerm :: Term }
  deriving (Eq, Show)

predictor :: Model -> Schema -> Term -> Predictor
predictor m s step = Predictor m s (simplify (reportTerm m s step))

-- The interpreter can prepare the generated report directly. Keep the
-- simplified form for emitted artifacts and the content store.
runtimePredictor :: Model -> Schema -> Term -> Predictor
runtimePredictor m s step = Predictor m s (reportTerm m s step)

-- Keep a step and its derived predictor together for certification.
-- Parsing a cost file alone cannot establish this association.
data PredictedStep = PredictedStep Term Predictor

predictStep :: Model -> Schema -> Term -> PredictedStep
predictStep m s step = PredictedStep step (predictor m s step)

stepPrediction :: PredictedStep -> (Term,Predictor)
stepPrediction (PredictedStep t p) = (t,p)

-- | Use a trusted local store. The artifact points to a Core DAG, so
-- predictors can share subterms and a damaged child invalidates a hit.
-- Bump this version for changes to pricing, translation or simplification.
cachedPredictor :: FilePath -> Model -> Schema -> Term -> IO (PredictedStep,Bool)
cachedPredictor dir model layout step = do
  source <- storeTerm dir step
  let tag = "predictor/2/" ++ modelName model ++ "/" ++ schemaName layout
      key = artifactKey (B.pack tag) [source]
  record <- loadArtifact dir key
  found <- case record >>= parseDigest . B.unpack of
    Nothing -> pure Nothing
    Just root -> loadTerm dir root
  case found of
    Just term -> pure (PredictedStep step (Predictor model layout term),True)
    Nothing -> do
      let p = predictor model layout step
      root <- storeTerm dir (predictionTerm p)
      storeArtifact dir key (B.pack (show root))
      pure (PredictedStep step p,False)

-- | Generate the report before the compiler simplification pass.
reportTerm :: Model -> Schema -> Term -> Term
reportTerm model s step = case s of
  Standard -> costTerm model step
  WithAllocation -> wrapper model step >>> Snd >>> project (layout s)
  where
    -- The diagnostic wrapper returns (value,((time,space),(peak,allocation))).
    project (Leaf Time) = Fst >>> Fst
    project (Leaf Space) = Fst >>> Snd
    project (Leaf Allocation) = Snd >>> Snd
    project (Branch l r) = Pair (project l) (project r)

newtype Report = Report { fields :: [(String, Natural)] } deriving (Eq, Show)

lookupBound :: String -> Report -> Maybe Natural
lookupBound name = lookup name . fields

-- | Compare reports for the same boundary and cost model. A tie or a
-- tradeoff keeps the original, including when allocation is published.
improves :: Report -> Report -> Bool
improves (Report original) (Report candidate) =
  map fst original == map fst candidate && all (/= GT) order && LT `elem` order
  where order = zipWith compare (map snd candidate) (map snd original)

decodeReport :: Schema -> Val -> Either String Report
decodeReport s x = Report <$> walk (layout s) x
  where
    walk (Leaf f) v = case asNat v of
      Just n -> Right [(fieldName f,n)]
      Nothing -> Left ("expected numeral for " ++ fieldName f)
    -- Nonzero numerals are also pairs. Only zero lacks a pair constructor.
    walk (Branch l r) v
      | isZero v = Left "expected pair in cost report"
      | otherwise = (++) <$> walk l (fstV v) <*> walk r (sndV v)

-- The header stays a comment for ordinary core readers. Version 1 fixes
-- the model and schema definitions above, including units and positions.
printPredictor :: Predictor -> String
printPredictor = renderedText . renderPredictor

renderPredictor :: Predictor -> Rendered
renderPredictor p = result { renderedText = header ++ "\n" ++ renderedText result }
  where
    header = unwords ["--","newlang-cost","1",modelName (predictionModel p),schemaName (schema p)]
    result = renderTerm "cost" (predictionTerm p)

parsePredictor :: String -> Either String Predictor
parsePredictor src = case lines src of
  [] -> Left "missing cost metadata"
  header : body -> do
    when (any (isPrefixOf ["--","newlang-cost"] . words) body)
      (Left "duplicate cost metadata")
    case words header of
      ["--","newlang-cost","1",model,name] ->
        Predictor <$> parseModel model <*> parseSchema name <*> parseTerm src
      _ -> Left "missing or unsupported cost metadata"
