-- Build with ghc -O1 -isrc -iexperiments/surface. See surface-fusion.md.
import StudyHosts (fusionHost)
import StudyHosts (fusionContract)
import Control.Monad (forM,forM_,unless,when)
import Core.Cost
import Core.Eval (preparePredictor)
import Core.Report (predictionModel, schema, Schema(..))
import Core.Value
import Families (load)
import Induction
import Numeric.Natural (Natural)
import PersistenceHost (readStudy,request)
import PublicLaw
import Rewrite
import SyntaxStudy
import System.Environment (getArgs)

type Edit = [Natural]
type Inputs = (Maybe Edit,Edit)

edits :: [Edit]
edits = [[]] ++ [[x] | x <- ns] ++ [[x,y] | x <- ns,y <- ns]
  where ns = [0..3]

messages :: [Val]
messages = map (request . map N) edits

domain :: [Inputs]
domain = [(a,b) | a <- Nothing:map Just edits, b <- edits]

encode :: Inputs -> (Val,Val)
encode (a,b) = (maybe zeroV (request . map N) a,request (map N b))

answer :: Inputs -> Val
answer (a,b) = pairV (request (map N b)) (if fmap (map bump) a == Just (map double b) then N 1 else N 0)
  where
    bump x = (x+1) `mod` 4
    double x = (2*x) `mod` 4

-- Measurements audit the selector. They are never supplied to it.
audit :: Bool -> Model -> (Plan,[Cost]) -> IO [Cost]
audit published model (plan,bounds) = do
  let p = report plan
      predict = preparePredictor p
  unless (predictionModel p == model && schema p == Standard && length bounds == length domain) $
    fail "wrong predictor or scope"
  forM (zip domain bounds) $ \(inputs,bound) -> do
    let (s,i) = encode inputs
        x = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)
        (v,cost) = measure model (step plan) x
    unless (v == answer inputs && costTime cost <= costTime bound && costSpace cost <= costSpace bound) $
      fail ("wrong answer or unsound report on " ++ show inputs)
    when published $
      unless (predict x == pairV (N (costTime bound)) (N (costSpace bound))) $
        fail ("published report changed on " ++ show inputs)
    pure cost

worst :: [Cost] -> Cost
worst xs = Cost (maximum (map costTime xs)) (maximum (map costSpace xs))

checkChoice :: Assessment -> Policy -> Side -> IO ()
checkChoice evidence policy expected = do
  plan <- checked (select policy evidence)
  unless (side plan == expected) (fail ("unexpected selection for " ++ show policy))

study :: Bool -> Bool -> Offer -> Model -> IO ()
study published repeated offer model = do
  evidence <- checked (assessStream model (zeroV:messages) messages offer)
  let ps = profiles evidence
  [before,after] <- mapM (audit published model) ps
  [source,target] <- pure (map snd ps)
  let regress field xs ys = length (filter id (zipWith (>) (map field ys) (map field xs)))
      countsFor xs ys = (regress costTime xs ys,regress costSpace xs ys)
      measured = countsFor before after
      predicted = countsFor source target
      showCost (Cost t s) = show (t,s)
      label = if repeated then "Repeated" else "Ordinary"
  chosen <- checked (select Preserve evidence)
  putStrLn (label ++ " " ++ modelName model ++ "  " ++ show (length domain) ++ " boundaries")
  putStrLn ("  peaks measured " ++ showCost (worst before) ++ " -> " ++ showCost (worst after)
            ++ ", increases " ++ show measured)
  putStrLn ("  peaks reported " ++ showCost (worst source) ++ " -> " ++ showCost (worst target)
            ++ ", increases " ++ show predicted ++ ", preserve selects " ++ show (side chosen))
  let sample x = case lookup x (zip domain (zip (zip before source) (zip after target))) of
        Just ((l,bl),(r,br)) ->
          putStrLn ("  " ++ show x ++ " measured " ++ showCost l ++ " -> " ++ showCost r
                    ++ ", reported " ++ showCost bl ++ " -> " ++ showCost br)
        Nothing -> fail "missing witness"
  case (model,repeated) of
    (Reference,False) -> do
      unless (measured == (0,0) && predicted == (0,0)) (fail "unexpected regression")
      checkChoice evidence Preserve Rhs
      sample (Just [0],[])
      sample (Just [3,0],[2,0])
    (Reference,True) -> do
      unless (fst measured > 0 && fst predicted > 0) (fail "missing repeated work")
      sample (Just [3,0],[2,0])
      checkChoice evidence Preserve Lhs
      checkChoice evidence (Ceiling (Cost 3650 290)) Lhs
      checkChoice evidence (Ceiling (Cost 3700 225)) Rhs
      failure ["no implementation"] (select (Ceiling (Cost 3650 225)) evidence)
    (Digits,_) -> do
      unless (measured == (0,0) && snd predicted > 0) (fail "missing space bound discrepancy")
      sample (Just [0,2],[0,2])
      checkChoice evidence Preserve Lhs
      checkChoice evidence (Ceiling (Cost 2500 200)) Rhs

contracts :: Proof -> Decl -> IO ()
contracts proof decl = do
  let host = fusionContract
  let reason = ["precondition of safe"]
  failure reason (compileOffer proof decl Lhs host)
  reverseOffer <- checked (compileOffer proof decl Rhs host)
  failure reason (alternative reverseOffer)
  evidence <- checked (assess Reference [(zeroV,zeroV)] reverseOffer)
  checkChoice evidence Preserve Rhs

main :: IO ()
main = do
  published <- elem "--published" <$> getArgs
  transform <- load "experiments/surface/views/Transform.surface"
  helpers <- load "experiments/surface/induction/Helpers.surface"
  relations <- readStudy "induction/Relations.laws" >>= checked . uncurry parseLaws
  decl <- readFile (fixture "Edits") >>= checked . declaration "Edits"
  let host = fusionHost
  forM_ [False,True] $ \repeated -> do
    let path = if repeated then "experiments/surface/fusion/Repeat.surface" else fixture "Equality"
    eq <- load path
    proof <- checked (prove [("Transform",transform),("Equality",eq)] helpers (take 1 relations))
    unless repeated (contracts proof decl)
    offer <- checked (compileOffer proof decl Lhs host)
    checked (alternative offer)
    failure ["empty caller domain"] (assess Reference [] offer)
    failure ["missing initial"] (assessStream Reference messages messages offer)
    failure ["successor outside"] (assessStream Reference [zeroV] messages offer)
    mapM_ (study published repeated offer) [Reference,Digits]
