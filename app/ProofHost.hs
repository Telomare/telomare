-- | Keep compile-time selection and per-record selection on the same
-- policy. Timing the host is separate from measuring the abstract step.
module ProofHost (buildStep, interpreterHost) where

import Control.Exception (evaluate)
import Control.Monad (forM, forM_, unless, when)
import Data.List (intercalate, minimumBy, nubBy)
import Data.List.NonEmpty (NonEmpty(..), toList)
import Data.Ord (comparing)
import GHC.Clock (getMonotonicTimeNSec)
import Numeric.Natural (Natural)
import System.Exit (die)
import System.IO
import System.Timeout (timeout)

import Core.Cost
import Core.Eval (evalWith)
import Core.Selection
import Core.Report (Field(..),fieldName,PredictedStep,predictStep,cachedPredictor,stepPrediction,schemaName)
import qualified Core.Recurrence as Recurrence
import Core.Term
import Core.Value
import Options (Policy(..), BuildScope(..))
import Surface.Plans (StepPlan(..))

traceChoice :: String -> IO ()
traceChoice = hPutStrLn stderr . ("proof-opt: " ++)

describe :: [(String,Natural)] -> String
describe bounds = intercalate ", " [name ++ " " ++ show n | (name,n) <- bounds]

choice :: Int -> String
choice 0 = "kept original"
choice i = "chose rewrite " ++ show i

showDecision :: Decision -> IO ()
showDecision d = do
  let result = maybe "no plan fits" choice (selected d)
      summaries = zipWith (\i r -> show i ++ " (" ++ describe r ++ ")") [0::Int ..] (maxima d)
  traceChoice (intercalate ", " summaries ++ ", frontier " ++ show (frontier d) ++ ", " ++ result)

traceCache :: String -> Bool -> IO ()
traceCache label hit = hPutStrLn stderr ("store: " ++ label ++ if hit then " [cached]" else " [miss]")

predict :: Policy -> Term -> IO PredictedStep
predict policy t = do
  let model = costModel policy
      schema = reportSchema policy
  case analysisStore policy of
    Nothing -> pure (predictStep model schema t)
    Just dir -> do
      (p,hit) <- cachedPredictor dir model schema t
      traceCache ("predictor " ++ modelName model ++ "/" ++ schemaName schema) hit
      pure p

buildStep :: Policy -> BuildScope -> NonEmpty StepPlan -> IO PredictedStep
buildStep policy Smallest (original :| []) = predict policy (planStep original)
buildStep policy Smallest compiled = do
  let plans = fmap planStep compiled
  let sizes = map termSize (toList plans)
      (n,_) = minimumBy (comparing snd) (zip [0..] sizes)
  traceChoice ("core nodes " ++ intercalate " -> " (map show sizes) ++ ", " ++ choice n)
  predict policy (toList plans !! n)
buildStep policy (FiniteDomain file) compiled = do
  domain <- readFile file >>= either die pure . parseDomain
  plans <- mapM (predict policy . planStep) (toList compiled)
  (count,d) <- either die pure (certifyWith (resourceCaps policy) domain plans)
  traceChoice ("worst bounds over " ++ show count ++ " boundaries (" ++ modelName (costModel policy) ++ ")")
  showDecision d
  case selected d of
    Nothing -> die "no single checked plan meets all ceilings on this domain"
    Just i -> pure (plans !! i)
buildStep policy (AllInputs reuse limits) compiled = do
  let model = costModel policy
      plans = map planStep (toList compiled)
      functions = nubBy (\a b -> snd a == snd b) (concatMap planFunctions compiled)
  inferred <- forM (if reuse then zip [1::Int ..] functions else []) $ \(i,(name,body)) -> do
    let label = name ++ "#" ++ show i
    result <- case analysisStore policy of
      Nothing -> pure (Recurrence.inferContract model body)
      Just dir -> do
        (r,hit) <- Recurrence.cachedContract dir model body
        traceCache ("contract " ++ label ++ " " ++ modelName model) hit
        pure r
    pure (label,result)
  let contracts = [(name,c) | (name,Right c) <- inferred]
      analyze step
        | null contracts = (,[]) <$> Recurrence.bounds model step
        | otherwise = Recurrence.boundsWith model contracts step
      reports = map analyze plans
      results = map (fmap fst) reports
      describeBound reserve (field,v) = fieldName field ++ " <= " ++
        (if field == Space then reserve else "") ++ Recurrence.render v
      summary reserve = intercalate ", " . map (describeBound reserve)
      describe (bs,names) = summary "H0+" bs ++
        (if null names then "" else ", applied " ++ intercalate ", " names)
  traceChoice ("all states and inputs (" ++ modelName model ++
               "), L = 2*(|state|+|input|)+3, D = digits(L), H0 = inherited space")
  when reuse $ do
    traceChoice "contracts use L >= 3 bounding argument magnitude, D = digits(L), space is additional"
    when (null inferred) (traceChoice "no eligible unary traversals")
    forM_ inferred $ \(name,r) ->
      traceChoice ("contract " ++ name ++ ": " ++ either ("inconclusive: " ++)
                   (summary "" . Recurrence.contractBounds) r)
  forM_ (zip [0::Int ..] reports) $ \(i,r) ->
    traceChoice ("plan " ++ show i ++ ": " ++ either ("inconclusive: " ++) describe r)
  case Recurrence.select limits results of
    Nothing -> die "could not certify any checked plan for all inputs"
    Just i -> traceChoice (choice i) >> predict policy (plans !! i)

-- Force every field and the selection before ending the timed interval.
-- Otherwise lazy comparison or logging can move predictor work outside it.
forceDecision :: Decision -> ()
forceDecision d = foldr (\r z -> foldr (\(_,n) t -> n `seq` t) z r) () (maxima d)
  `seq` length (frontier d) `seq` maybe () (\i -> i `seq` ()) (selected d)

interpreterHost :: Policy -> NonEmpty Term -> Bool -> Bool -> Maybe Integer -> Val -> Maybe Int -> IO ()
interpreterHost policy plans costs measured budget seed cutoff = do
  let model = costModel policy
      search = rewriteSearch policy
      caps = resourceCaps policy
      terms = toList plans
      comparePlans = length terms > 1
      needsReport = comparePlans || costs || budget /= Nothing || not (null caps) || cutoff /= Nothing
  -- A zero timeout rejects every record without preparing a predictor.
  -- Keep disk access and preparation outside the per-record timeout.
  predictions <- if not needsReport || cutoff == Just 0 then pure [] else do
    start <- getMonotonicTimeNSec
    ps <- mapM (predict policy) terms
    let fs = map (forecastWith . snd . stepPrediction) ps
    when (search /= Nothing || cutoff /= Nothing || not (null caps)) $ do
      mapM_ evaluate fs
      end <- getMonotonicTimeNSec
      when measured $ hPutStrLn stderr ("predictor setup: " ++ show (end-start) ++ " ns elapsed")
    pure fs
  let executors = map execute terms
      suffix = "  (" ++ modelName model ++ " model)"
      execute t =
        let fast = evalWith (model == Digits) t
        in \x -> if measured then do
             let (r,Cost time peak) = measure model t x
             hPutStrLn stderr ("measured: time " ++ show time ++ ", space " ++ show peak ++ suffix)
             pure r
           else pure (fast x)
      assess x = do
        reports <- either die pure (mapM ($ x) predictions)
        d <- either die pure (decide caps (map (:[]) reports))
        evaluate (forceDecision d)
        pure d
      choose _ | not needsReport = pure (Just 0)
      choose x = do
        start <- getMonotonicTimeNSec
        completed <- case cutoff of
          Nothing -> Just <$> assess x
          Just us -> timeout us (assess x)
        end <- getMonotonicTimeNSec
        when (measured && (search /= Nothing || cutoff /= Nothing || not (null caps))) $
          hPutStrLn stderr ("selection: " ++ show (end-start) ++ " ns elapsed, " ++
            show (length terms) ++ " plans")
        case completed of
          Nothing -> reject "prediction incomplete (timeout)"
          Just d -> do
            when (comparePlans || not (null caps)) (showDecision d)
            case selected d of
              Nothing -> reject "no checked plan meets all ceilings"
              Just n -> do
                let report = maxima d !! n
                when costs $ hPutStrLn stderr ("bound:    " ++ describe report ++ suffix)
                case (budget,lookup "time" report) of
                  (Just limit,Just t) | toInteger t > limit -> reject "the time bound exceeds the budget"
                  _ -> pure (Just n)
      reject message = hPutStrLn stderr ("rejected: " ++ message) >> pure Nothing
      loop s = do
        eof <- isEOF
        unless eof $ do
          line <- getLine
          if all (`elem` " \t") line then loop s else do
            input <- either die pure (parseVal line)
            let x = boundary s input
            chosen <- choose x
            case chosen of
              Nothing -> loop s
              Just n -> do
                r <- (executors !! n) x
                putStrLn (showVal (sndV r))
                hFlush stdout
                loop (fstV r)
  loop seed
