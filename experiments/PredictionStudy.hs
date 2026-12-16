module PredictionStudy where

import ArenaPrediction
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import BoundaryChecks (sourceFor)
import Control.Monad (forM,forM_,unless)
import Control.Monad.Trans.Except
import Core.Cost (Model(..),modelName)
import Core.Eval (run)
import Core.Library
import Core.Report (Schema(..),predictionTerm,predictorFor)
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.List (intercalate,isPrefixOf,isSuffixOf,sort)
import LifetimeChecks (smallCases)
import qualified Main as Bench
import Numeric.Natural
import SessionChecks (accept,inputT,stateT,loadStep)
import System.Directory
import System.IO

int :: Natural -> Int
int n | n <= fromIntegral (maxBound :: Int) = fromIntegral n
      | otherwise = error "trial too large for machine"

type Sample = (G.Graph,M.Flat)
prepare :: Code -> Sample
prepare code = (graph,M.flatten (M.prepare graph))
  where graph = G.lower G.Branch code

-- The raw adapter loads the unshared tree once and decodes the result
-- without borrowing an arithmetic bank. Isolate dispatch allocation.
raw :: M.Flat -> Int -> Int -> Val -> (Either M.Failure Val,M.Stats)
raw f c w = fst . M.executeFlat M.OnFull c w (M.fuelSlots f) f

check :: Sample -> Val -> Val -> IO Estimate
check (graph,f) x oracle = do
  let e = predict graph x
      c = int (storage x + fresh e)
      w = int (bank e)
      (r,stats) = raw f c w x
      actual = M.pairCells stats + M.limbCells stats - int (storage x)
      problem = show (x,e,r,stats)
  unless (answer e == oracle && r == Right oracle && M.collections stats == 0 &&
          actual >= 0 && actual <= int (fresh e)) (fail problem)
  -- The streaming loader may need more scratch than dispatch itself.
  let width = max w (int (storage x))
      limited k = do
        source <- sourceFor (showVal x)
        runExceptT $ do
          a <- B.vm (M.startBoundary M.OnFull c width f)
          (v,_,_) <- B.parse a (B.Limits c width 65536 4096 65536) source
          () <$ B.vm (M.dispatchWithin (Just k) f a v)
      n = int (instructions e)
  full <- limited n
  short <- limited (n-1)
  unless (full == Right () && short == Left M.InstructionLimit)
    (fail (show (full,short) ++ problem))
  pure e

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

session :: M.Flat -> Envelope -> Val -> IO S.Session
session f env s = do
  seed <- sourceFor (showVal s)
  let limits = B.Limits (int (cells env)) (int (wordsNeeded env)) 65536 4096
                 (int (outputBytes env))
  S.initialize S.Deferred M.OnFull limits (int (instructions (dispatch env))) f
    (Just seed) >>= either (fail . show) pure

record :: Sample -> Val -> Val -> IO Val
record (g,f) s i = do
  let env = envelope g (boundary s i)
      y = answer (dispatch env)
  h <- session f env s
  info <- accept h (showVal i) (showVal (sndV y))
  let stats = B.arenaStats (S.report info)
  -- Settlement always collects once. Input counting may collect once.
  unless (M.collections stats <= 2 && M.highWater stats <= int (cells env))
    (fail (show (env,info)))
  pure (fstV y)

fixtures :: IO ()
fixtures = do
  files <- sort . filter (\s -> "ok_" `isPrefixOf` s && ".surface" `isSuffixOf` s)
           <$> listDirectory "test/cases"
  counts <- mapM file files
  hPutStrLn stderr (show (length files,sum counts) ++ " fixture programs and records")
  where
    file name = do
      let path = "test/cases/" ++ name
          prefix = "-- input: "
      src <- readFile path
      let inputs = [drop (length prefix) l | l <- lines src,prefix `isPrefixOf` l]
      code <- compile True <$> loadStep path
      values <- mapM (either fail pure . parseVal) inputs
      let sample@(g,f) = prepare code
          sequenceOf _ [] = []
          sequenceOf s (i:is) =
            let env = envelope g (boundary s i)
            in (s,i,env) : sequenceOf (fstV (answer (dispatch env))) is
          rows = sequenceOf zeroV values
          peak field = int (maximum [field env | (_,_,env) <- rows])
          limits = B.Limits (peak cells) (peak wordsNeeded) 65536 4096 (peak outputBytes)
      h <- S.openWith S.Deferred M.OnFull limits (peak (instructions . dispatch)) f
             >>= either (fail . show) pure
      forM_ rows $ \(s,i,env) -> do
        let x = boundary s i
        _ <- check sample x (run code x)
        _ <- record sample s i
        _ <- accept h (showVal i) (showVal (sndV (answer (dispatch env))))
        pure ()
      pure (length inputs)

histories :: IO ()
histories = do
  -- A 64-bit input count can carry into word two when the host
  -- constructs (0,count), even though both operands are immediate.
  let operand = N (bit 63-1)
      sumStep = Pair stateT (inputT >>> addT)
  _ <- record (prepare (compile True sumStep)) zeroV (pairV operand operand)
  let dup t = Pair t t
      sample@(g,f) = prepare (compile True (Pair (dup inputT) (dup stateT)))
  forM_ [listV [N 1,N 2],N (bit 80),pairV (N (bit 127)) (N 3)] $ \xs -> do
    let seed = pairV xs xs
        first = envelope g (boundary zeroV xs)
        next = envelope g (boundary seed zeroV)
        both = next {cells=max (cells first) (cells next),
                     wordsNeeded=max (wordsNeeded first) (wordsNeeded next),
                     outputBytes=max (outputBytes first) (outputBytes next)}
    shared <- session f both zeroV
    _ <- accept shared (showVal xs) "1"
    _ <- accept shared "0" (showVal (pairV seed seed))
    _ <- record sample seed zeroV
    pure ()
  let square = Pair one (inputT >>> dup Id >>> mulT)
  forM_ [Id,square,Pair inputT inputT,Pair (dup inputT) one] $ \t ->
    forM_ [40,63,64,127,128] $ \b ->
      forM_ [bit b-1,bit b,bit b+1] $ \n -> do
        _ <- record (prepare (compile True t)) zeroV (N n)
        pure ()

-- Continue exactly once before stopping, including when the fuel tail
-- must be rebuilt as a multi-limb value during a Back instruction.
wideFuel :: IO ()
wideFuel = do
  let body = cond Id (stop one) (go Zero)
      ts = [Repeat body,Repeat (Pair Id (Pair Id Id >>> Repeat body))]
  forM_ ts $ \t -> do
    let code = compile True t
    forM_ [63,64,128,192] $ \b ->
      forM_ [bit b-1,bit b,bit b+1] $ \n -> do
        let x = pairV (N n) (N 1)
        _ <- check (prepare code) x (run code x)
        pure ()

arithmetic :: IO ()
arithmetic = do
  let nums = map N ([0,1,7] ++ [n | b <- [32,63,64,127,128,192,256],
                                      n <- [bit b-1,bit b,bit b+1]])
      xs = nums ++ [pairV (N 2) v | v <- nums]
      pairs p = [pairV a b | a <- xs,b <- xs,
                  p /= PAdd || asNat a /= Nothing || spineLen b <= 10]
  rows <- forM allPrims $ \p -> do
    let sample@(_,f) = prepare (KPrim p)
    forM (pairs p) $ \x -> do
      e <- check sample x (primVal p x)
      let c = int (storage x + fresh e)
          findWidth w = case raw f c w x of
            (Left M.ScratchExhausted,_) | w < int (bank e) -> findWidth (w+1)
            (Right y,stats) | y == answer e ->
              pure (int (bank e)-w,c-M.pairCells stats-M.limbCells stats)
            r -> fail (show (p,x,w,r))
      findWidth 1
  let gaps = concat rows
      summarize field = (length (filter ((==0) . field) gaps),maximum (map field gaps))
  hPutStrLn stderr (show (length gaps) ++ " arithmetic checks, (exact,max excess) words "
    ++ show (summarize fst) ++ ", cells " ++ show (summarize snd))

report :: String -> String -> Term -> Val -> IO ()
report name model term i = do
  let code = compile True term
      sample@(g,f) = prepare code
      x = Bench.boundary i
      env = envelope g x
  e <- check sample x (run code x)
  _ <- record sample zeroV i
  -- Verify the comparison capacities also suffice for actual host
  -- transactions. The raw counters below isolate dispatch collections.
  forM_ [512,65536] $ \c -> do
    h <- session f (env {cells=c}) zeroV
    _ <- accept h (showVal i) (showVal (sndV (answer e)))
    pure ()
  let runAt c = raw f c (int (bank e)) x
      (r,stats) = runAt 512
      actual = M.pairCells stats + M.limbCells stats - int (storage x)
      (r',stats') = runAt 65536
  unless (r == Right (answer e) && r' == r &&
          actual <= int (fresh e) &&
          (cells env > 512 || M.collections stats == 0) &&
          (cells env > 65536 || M.collections stats' == 0)) (fail name)
  putStrLn (intercalate "," ([name,model] ++ map show
    [instructions e,work e,bank e,wordsNeeded env,initial env,fresh e,
     fromIntegral actual,cells env,outputBytes env,fromIntegral (M.collections stats),
     fromIntegral (M.collections stats')]))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  n <- smallCases $ \_ code inputs -> do
    let sample = prepare code
    forM_ inputs $ \x -> check sample x (run code x) >> pure ()
  hPutStrLn stderr (show (n `div` 2) ++ " small dispatch checks")
  arithmetic
  wideFuel
  histories
  fixtures
  putStrLn "program,model,instructions,work_score,bank_words,host_words,initial_bound,fresh_bound,actual_fresh,session_cells,output_bytes,gc_512,gc_65536"
  report "pulse" "step" (Pair Zero (inputT >>> Repeat (go (Pair one Id >>> mulT))))
    (pairV (N 100000) zeroV)
  forM_ (drop 2 Bench.cases) $ \(name,source,input,_) -> do
    t <- source
    let size = case name of
          "reverse" -> 64
          "sum" -> 32
          "gcd" -> 8
          _ -> 7
    report name "step" t (input size)
    forM_ [Reference,Digits] $ \m ->
      report name (modelName m) (predictionTerm (predictorFor m Standard t)) (input size)
