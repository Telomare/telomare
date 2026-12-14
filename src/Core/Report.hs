-- | Static report metadata (14.1). The versioned schema names identify
-- closed layouts, so every published layout has time and space exactly once.
module Core.Report
  ( parseModel, Schema(..), schemaName, parseSchema, Field(..), Layout(..), layout
  , fieldName, meaning, unit, Report, decodeReport, lookupBound, fields
  , Predictor, predictor, predictorFor, reportTerm, reportTermFor, predictionModel, schema, predictionTerm
  , printPredictor, parsePredictor
  ) where

import Control.Monad (when)
import Data.List (isPrefixOf)
import Numeric.Natural (Natural)

import Core.Cost (Model(..), modelName)
import Core.CostProgram (Mode(Prefix, Intrinsics), costTerm, wrapper)
import Core.Opt (simplify)
import Core.Term
import Core.Text (parseTerm, printTerm)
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

data Field = Time | Space | Allocation deriving (Eq, Show)
data Layout = Leaf Field | Branch Layout Layout deriving (Eq, Show)

layout :: Schema -> Layout
layout Standard = Branch (Leaf Time) (Leaf Space)
layout WithAllocation = Branch (Leaf Time) (Branch (Leaf Space) (Leaf Allocation))

fieldName, meaning :: Field -> String
fieldName Time = "time"
fieldName Space = "space"
fieldName Allocation = "allocation"
meaning Time = "computational work of the step"
meaning Space = "peak live storage including the input boundary"
meaning Allocation = "cumulative storage allocated during the step"
unit :: Model -> Field -> String
unit Reference Time = "reference work units (6.3)"
unit Digits Time = "digits work units (Core.Cost.primCV)"
unit _ _ = "storage units (6.1)"

data Predictor = Predictor { predictionModel :: Model, schema :: Schema, predictionTerm :: Term }
  deriving (Eq, Show)

predictor :: Schema -> Term -> Predictor
predictor = predictorFor Reference

predictorFor :: Model -> Schema -> Term -> Predictor
predictorFor m s step = Predictor m s (simplify (reportTermFor m s step))

-- | Generate the report before the compiler simplification pass.
reportTerm :: Schema -> Term -> Term
reportTerm = reportTermFor Reference

reportTermFor :: Model -> Schema -> Term -> Term
reportTermFor model s step = case s of
  Standard -> costTerm mode step
  WithAllocation -> wrapper mode step >>> Snd >>> project (layout s)
  where
    mode = case model of
      Reference -> Prefix
      Digits -> Intrinsics
    -- The diagnostic wrapper returns (value,((time,space),(peak,allocation))).
    project (Leaf Time) = Fst >>> Fst
    project (Leaf Space) = Fst >>> Snd
    project (Leaf Allocation) = Snd >>> Snd
    project (Branch l r) = Pair (project l) (project r)

newtype Report = Report { fields :: [(String, Natural)] } deriving (Eq, Show)

lookupBound :: String -> Report -> Maybe Natural
lookupBound name = lookup name . fields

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
printPredictor p = unwords ["--","newlang-cost","1",modelName (predictionModel p),
                            schemaName (schema p)] ++ "\n" ++ printTerm "cost" (predictionTerm p)

parsePredictor :: String -> Either String Predictor
parsePredictor src = case lines src of
  [] -> Left "missing cost metadata"
  header : body -> do
    when (any (isPrefixOf ["--","newlang-cost"] . words) body)
      (Left "duplicate cost metadata")
    case words header of
      ["--","newlang-cost","1",model,name] ->
        Predictor <$> parseModel model <*> parseSchema name <*> parseTerm (unlines body)
      _ -> Left "missing or unsupported cost metadata"
