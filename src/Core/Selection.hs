-- | Choose one implementation for a single boundary or a stream.
-- All reports in a comparison use the same model, schema and
-- boundary order. Plan zero is always the source program.
module Core.Selection
  ( Ceilings, Decision(..), decide, boundary, forecast, forecastWith
  , TimeDecision(..), decideTime, decideBounded
  , Domain, parseDomain, certify, certifyWith, certifyStream, boundedResources ) where

import Control.Monad (unless, when)
import Data.Bifunctor (first)
import Data.Char (isSpace)
import Data.List (minimumBy, sortOn, transpose)
import Data.Ord (comparing)
import qualified Data.Set as S
import Numeric.Natural (Natural)
import Core.Cost (Model)
import Core.Eval (evalWith, preparePredictor)
import Core.Growth (successorBound)
import Core.Recurrence (upperUsage)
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

-- Compared carries the original plan indices of the reported rows.
-- Its frontier is local to those rows, not the full Pareto frontier.
data TimeDecision = Certified Int Natural | OverLimit Natural
                  | Excluded [(Field,Natural)] | Compared [Int] Decision
  deriving (Eq,Show)

-- | One boundary, a common schema and only time limits. Each lazy
-- report must be covered by the supplied lower and optional upper bound.
-- Preserve equal times for space, allocation and source-order tie breaks.
decideTime :: Maybe Natural -> Maybe Natural
           -> [(Natural,Maybe Natural,Either String Report)] -> Either String TimeDecision
decideTime ceiling budget rows =
  decideBounded [(Time,n) | Just n <- [ceiling]] budget
    [ ([(Time,lo)],[(Time,t) | Just t <- [hi]],r) | (lo,hi,r) <- rows ]

-- | Each plan supplies lower bounds, upper bounds and a lazy report.
-- Omitted fields give no evidence. Space here includes inherited storage.
decideBounded :: Ceilings -> Maybe Natural
              -> [(Ceilings,Ceilings,Either String Report)] -> Either String TimeDecision
decideBounded _ _ [] = Left "no source plan"
decideBounded caps budget rows =
  let indexed = zip [0..] rows
      fits hi = all (\(f,n) -> maybe False (<= n) (lookup f hi)) caps
      violations lo = [(f,l) | (f,n) <- caps, Just l <- [lookup f lo], l > n]
      feasibleTimes = [u | (_,hi,_) <- rows, fits hi, Just u <- [lookup Time hi]]
      -- A post-selection budget alone cannot authorize a tradeoff.
      limit = case (caps,rows) of
        ([],[_]) -> budget
        ([],_) -> Nothing
        _ -> case [n | (Time,n) <- caps] ++ feasibleTimes of
          [] -> Nothing
          ts -> Just (minimum ts)
      possible best (_, (lo,hi,_)) =
        let timely fields = case (best,lookup Time fields) of
              (Just t,Just u) -> u <= t
              (Nothing,_) -> True
              _ -> False
        in (fits hi && timely hi) ||
           (null (violations lo) && maybe True (\t -> maybe True (<= t) (lookup Time lo)) best)
      -- Without upper bounds try the least mandatory work first.
      -- Only the completed report can tighten the threshold here.
      priority (_,(lo,hi,_)) = case lookup Time hi of
        Just u -> (False,u)
        Nothing -> (True,maybe 0 id (lookup Time lo))
      -- Without a ceiling, evaluate the original first. Only a report
      -- no worse in every field can tighten the incumbent time.
      visit _ _ acc [] = Right (sortOn fst acc)
      visit best original acc (row@(i,(_,_,result)):rest)
        | not (possible best row) = visit best original acc rest
        | otherwise = do
            r <- result
            t <- maybe (Left "missing time field") Right (lookupBound "time" r)
            let base = case original of Nothing -> r; Just b -> b
                eligible | null caps = r == base || improves base r
                         | otherwise = all (\(f,n) -> maybe False (<= n) (lookupBound (fieldName f) r)) caps
                next = if eligible then Just (maybe t (min t) best) else best
            visit next (Just base) ((i,r):acc) rest
  in case filter (possible limit) indexed of
    [] | all ((== Time) . fst) caps -> Right (OverLimit (minimum [l | (lo,_,_) <- rows, Just l <- [lookup Time lo]]))
       | otherwise -> Right (Excluded [v | (lo,_,_) <- rows, v <- take 1 (violations lo)])
    [(i,(_,hi,_))] | fits hi, Just u <- lookup Time hi
                   , maybe False (u <=) limit, maybe True (u <=) budget ->
      Right (Certified i u)
    candidates -> do
      let order = if null caps then candidates else sortOn priority candidates
      reports <- visit limit Nothing [] order
      Compared (map fst reports) <$> decide caps [[r] | (_,r) <- reports]

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)

forecast :: Model -> Schema -> Term -> Val -> Either String Report
forecast model layout = forecastWith . runtimePredictor model layout

forecastWith :: Predictor -> Val -> Either String Report
forecastWith p =
  let predict = preparePredictor p
  in predict `seq` (decodeReport (schema p) . predict)

-- | Prove closure and fixed per-step ceilings for one implementation.
-- Zero is always a valid seed. A host resuming a stream must check its
-- seed against the state cap, and each input against the input cap.
certifyStream :: Model -> Schema -> Natural -> Natural -> Ceilings -> Term
              -> Either String (Natural,Ceilings)
certifyStream model schema s i caps term = do
  next <- maybe (Left "no successor size bound") Right (successorBound s i term)
  when (next > s) (Left ("successor bound " ++ show next ++ " exceeds state limit " ++ show s))
  (next,) <$> boundedResources model schema s i caps term

-- | Price all boundaries within the two node limits. State closure
-- needs a separate proof before using these bounds for a stream.
boundedResources :: Model -> Schema -> Natural -> Natural -> Ceilings -> Term -> Either String Ceilings
boundedResources model schema s i caps term = do
  price <- maybe (Left "no resource bound") Right (upperUsage model term)
  -- Both upperUsage estimates are monotone in the two sizes, as is
  -- their fieldwise minimum. Compression never increases the size of
  -- the data trees. The exact size annotations cost only their digits.
  let Usage t fresh alloc = price s i
      inherited = 3 + digits s + digits i + s + i
      limits = [(Time,t),(Space,inherited + fresh)] ++ [(Allocation,alloc) | schema == WithAllocation]
  mapM_ (check limits) caps
  pure limits
  where
    check limits (field,cap) = case lookup field limits of
      Nothing -> Left "ceiling missing from schema"
      Just n -> when (n > cap) (Left (fieldName field ++ " bound " ++ show n ++ " exceeds limit " ++ show cap))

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
