-- | Keep compile-time selection and per-record selection on the same
-- policy. Timing the host is separate from measuring the abstract step.
module ProofHost (buildStep, interpreterHost) where

import Control.Exception (evaluate)
import Control.Monad (forM, forM_, unless, when)
import Data.List (intercalate, minimumBy, nubBy)
import Data.List.NonEmpty (NonEmpty(..), toList)
import Data.Maybe (isJust)
import Data.Ord (comparing)
import GHC.Clock (getMonotonicTimeNSec)
import Numeric.Natural (Natural)
import System.Exit (die)
import System.IO
import System.Timeout (timeout)

import Core.Cost
import Core.Eval (evalWith,inheritedSpace)
import Core.Selection
import Core.Report (Field(..),Usage(..),fieldName,PredictedStep,predictStep,cachedPredictor,stepPrediction,schemaName)
import qualified Core.Recurrence as Recurrence
import Core.Term
import Core.Value
import Options (Policy(..), BuildScope(..))
import Surface.Compile (Compiled,checkStateInvariant)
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

buildStep :: Policy -> BuildScope -> (Maybe Compiled,NonEmpty StepPlan) -> IO PredictedStep
buildStep policy Smallest (_,original :| []) = predict policy (planStep original)
buildStep policy Smallest (_,compiled) = do
  let plans = fmap planStep compiled
  let sizes = map termSize (toList plans)
      (n,_) = minimumBy (comparing snd) (zip [0..] sizes)
  traceChoice ("core nodes " ++ intercalate " -> " (map show sizes) ++ ", " ++ choice n)
  predict policy (toList plans !! n)
buildStep policy (FiniteDomain file) (_,compiled) = do
  domain <- readFile file >>= either die pure . parseDomain
  plans <- mapM (predict policy . planStep) (toList compiled)
  (count,d) <- either die pure (certifyWith (resourceCaps policy) domain plans)
  traceChoice ("worst bounds over " ++ show count ++ " boundaries (" ++ modelName (costModel policy) ++ ")")
  showDecision d
  case selected d of
    Nothing -> die "no single checked plan meets all ceilings on this domain"
    Just i -> pure (plans !! i)
buildStep policy (InductiveStream s i invariant) (original,compiled) = do
  -- A checked rewrite preserves the entire result, including the saved
  -- state. Its resource bounds still belong to its own implementation.
  forM_ invariant $ \name -> do
    source <- maybe (die "--state-invariant requires the seed compiler") pure original
    either die pure (checkStateInvariant name s i source)
    traceChoice ("proved state invariant " ++ name ++ " at zero and after every admissible step")
  let model = costModel policy
      schema = reportSchema policy
      check = case invariant of
        Nothing -> certifyStream model schema s i (resourceCaps policy)
        Just _ -> fmap (s,) . boundedResources model schema s i (resourceCaps policy)
      reports = [(n,t,check t) | (n,t) <- zip [0::Int ..] (map planStep (toList compiled))]
      summary (next,bs) = intercalate ", " (("successor nodes <= " ++ show next) :
        [fieldName f ++ " <= " ++ show v | (f,v) <- bs])
  traceChoice ("inductive stream (" ++ modelName model ++ "/" ++ schemaName schema ++
               "), state nodes <= " ++ show s ++ ", input nodes <= " ++ show i)
  forM_ reports $ \(n,_,r) ->
    traceChoice ("plan " ++ show n ++ ": " ++ either ("inconclusive: " ++) summary r)
  case [(map snd bs,n,t) | (n,t,Right (_,bs)) <- reports] of
    [] -> die "could not certify any checked plan for this stream"
    eligible -> do
      let (_,n,t) = minimumBy (comparing (\(bs,_,_) -> bs)) eligible
      traceChoice (choice n)
      predict policy t
buildStep policy (AllInputs reuse limits) (_,compiled) = do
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

-- Without a ceiling the original report is needed to rule out
-- tradeoffs. Lower bounds can still prune slower alternatives.
resourceChecks :: Policy -> [Term] -> Maybe Integer -> IO [Natural -> Val -> (Ceilings,Ceilings)]
resourceChecks policy terms budget
  | single && null caps && budget == Nothing = pure []
  | otherwise = do
      lows <- if any ((/= Time) . fst) caps
              then mapM (fmap Just . evaluate . Recurrence.lowerUsage model) terms
              else mapM (evaluate . fmap (\f x -> Usage (f x) 0 0) . Recurrence.timeLowerBound model) terms
      if not single && not (any isJust lows) then pure [] else do
        highs <- if null caps && not single then pure (map (const Nothing) terms)
                 else mapM (evaluate . Recurrence.upperUsage model) terms
        let bounds lo hi reserve x =
              let sizes = fstV x
                  price f = f (spineLen (fstV sizes)) (spineLen (sndV sizes))
                  fields r = [(Time,timeUnits r),(Space,reserve + extraSpace r),(Allocation,allocationUnits r)]
              in (maybe [] (fields . ($ x)) lo, maybe [] (fields . price) hi)
        pure (if any isJust lows || any isJust highs then zipWith bounds lows highs else [])
  where
    single = length terms == 1
    caps = resourceCaps policy
    model = costModel policy

interpreterHost :: Policy -> NonEmpty Term -> Bool -> Bool -> Maybe Integer -> Val -> Maybe Int -> IO ()
interpreterHost policy plans costs measured budget seed cutoff = do
  let model = costModel policy
      search = rewriteSearch policy
      caps = resourceCaps policy
      terms = toList plans
      comparePlans = length terms > 1
      needsReport = comparePlans || costs || budget /= Nothing || not (null caps) || cutoff /= Nothing
      timed = search /= Nothing || cutoff /= Nothing || not (null caps) || budget /= Nothing
  -- A zero timeout rejects every record without preparing a predictor.
  -- Keep disk access and preparation outside the per-record timeout.
  (checks,predictions) <- if not needsReport || cutoff == Just 0 then pure ([],[]) else do
    start <- getMonotonicTimeNSec
    checks <- if costs then pure [] else resourceChecks policy terms budget
    fs <- case analysisStore policy of
      Nothing -> pure (map (forecast model (reportSchema policy)) terms)
      Just _ -> map (forecastWith . snd . stepPrediction) <$> mapM (predict policy) terms
    when timed $ do
      -- Without a timeout, leave the shared fallback lazy until the first miss.
      when (null checks || cutoff /= Nothing) (mapM_ evaluate fs)
      end <- getMonotonicTimeNSec
      when measured $ hPutStrLn stderr ("predictor setup: " ++ show (end-start) ++ " ns elapsed")
    pure (checks,fs)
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
        let reports = map ($ x) predictions
            reserve = inheritedSpace x
            row check report = let (lo,hi) = check reserve x in (lo,hi,report)
            full = do
              rs <- sequence reports
              Compared [0..length terms-1] <$> decide caps (map (:[]) rs)
        result <- either die pure $ if null checks then full else
          decideBounded caps (fromInteger <$> budget) (zipWith row checks reports)
        case result of
          Compared ids d -> evaluate (length ids `seq` forceDecision d)
          Certified i t -> evaluate (i `seq` t `seq` ())
          OverLimit t -> evaluate (t `seq` ())
          Excluded reasons -> evaluate (foldr (\(_,n) z -> n `seq` z) () reasons)
        pure result
      choose _ | not needsReport = pure (Just 0)
      choose x = do
        start <- getMonotonicTimeNSec
        completed <- case cutoff of
          Nothing -> Just <$> assess x
          Just us -> timeout us (assess x)
        end <- getMonotonicTimeNSec
        when (measured && timed) $
          hPutStrLn stderr ("selection: " ++ show (end-start) ++ " ns elapsed, " ++
            show (length terms) ++ " plans")
        case completed of
          Nothing -> reject "prediction incomplete (timeout)"
          Just (Certified i t) -> do
            when (comparePlans || measured || not (null caps)) $
              traceChoice ("certified time <= " ++ show t ++ ", skipped prediction" ++
                           if comparePlans then ", " ++ choice i else "")
            pure (Just i)
          Just (OverLimit t) -> do
            when (measured || not (null caps)) $
              traceChoice ("certified time >= " ++ show t ++ ", skipped prediction")
            reject (if null caps then "the time bound exceeds the budget"
                                 else "no checked plan meets all ceilings")
          Just (Excluded reasons) -> do
            let reason i (f,n) = show i ++ " " ++ fieldName f ++ " >= " ++ show n
            traceChoice ("certified exclusions " ++ intercalate ", " (zipWith reason [0::Int ..] reasons)
                         ++ ", skipped prediction")
            reject "no checked plan meets all ceilings"
          Just (Compared ids d) -> do
            if length ids == length terms
              then when (comparePlans || not (null caps)) (showDecision d)
              else traceChoice ("evaluated predictors " ++ show ids ++ ", " ++
                    maybe "no plan fits" (choice . (ids !!)) (selected d))
            case selected d of
              Nothing -> reject "no checked plan meets all ceilings"
              Just n -> do
                let report = maxima d !! n
                when costs $ hPutStrLn stderr ("bound:    " ++ describe report ++ suffix)
                case (budget,lookup "time" report) of
                  (Just limit,Just t) | toInteger t > limit -> reject "the time bound exceeds the budget"
                  _ -> pure (Just (ids !! n))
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
