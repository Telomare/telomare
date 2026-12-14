module SiteWindowStudy where

import qualified ArenaPrediction as A
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Roots as R
import Control.Exception (evaluate)
import Control.Monad (forM_,unless,when)
import Core.Cost (Model(Digits),costTime,measureTime)
import Core.Eval (eval,evalWith)
import Core.Library (compile)
import Core.Term (Term)
import Core.Text (dagSize,parseTerm,printTerm)
import Core.Value
import Data.Bits (bit)
import qualified Data.IntSet as I
import Data.List (intercalate,maximumBy)
import Data.Ord (comparing)
import qualified Data.Set as S
import GHC.Stats (allocated_bytes,getRTSStats)
import qualified Main as Bench
import qualified PredictionStudy as P
import SiteWindowRule
import qualified SumWindowRule as W
import SurvivorPrediction
import SurvivorStudy (benchmarks,stressWith)
import System.Environment (getArgs)
import System.CPUTime (getCPUTime)
import System.IO
import System.Mem (performGC)

styles :: [Style]
styles = [minBound..maxBound]

comparePath :: Term -> Val -> Val -> IO ()
comparePath t s i = do
  let (g,_) = P.prepare (compile True t)
      x = P.boundary s i
  forM_ [(16,0),(65536,32)] $ \(c,w) -> do
    let expected = forecast (SumWindow c w) g x
    forM_ styles $ \style -> do
      let actual = scheduledForecast Always style c w g x
      unless (actual == expected) (fail (show (style,c,x,expected,actual)))

-- Test sparse slots, dead multi-limb entries and extra roots that
-- include current fuel and next state at a back edge.
controls :: IO ()
controls = do
  let ks = [(0,I.empty),(0,I.singleton 3),(3,I.fromList [1,3,6])]
  forM_ styles $ \style -> forM_ ks $ \key@(d,roots) -> do
    saved <- either fail pure (parseTerm (printTerm "site" (term style key)))
    let (_,flat) = P.prepare (compile True saved)
        run = eval saved
    forM_ [0,1,2,3] $ \a -> forM_ [0,2] $ \credit -> do
      let st = W.State 2 credit 3 4 1
          extra = take d [3,0,1]
          frame = [4,0,1,2,0,0,0]
          selected = extra ++ map (frame !!) (I.toList roots)
          want = W.step 20 5 1 a selected st
          x = input 20 5 1 a frame extra st
          y = run x
          arena = fst (P.raw flat 512 1 x)
      unless (W.decode y == want && arena == Right y)
        (fail (show (style,key,a,credit,want,y,arena)))
    when (style /= Eager) $ do
      let huge = bit 192
          -- Raw loading can represent four limbs with a one-word bank.
          -- Adding a selected wide root must overflow that bank.
          test a credit frame = fst (P.raw flat 512 1
            (input 20 5 1 a frame (replicate d 1) (W.State 0 credit 0 0 0)))
          wide = replicate 7 huge
          dead = [if I.member j roots then 1 else huge | j <- [0..6]]
          ok = either (const False) (const True)
      unless (ok (test 0 0 wide) && ok (test 2 2 wide) && ok (test 2 1 dead) &&
              (I.null roots || test 2 1 wide == Left M.ScratchExhausted))
        (fail ("unexpected root access " ++ show (style,key)))

width :: Key -> Int
width (d,roots) = d + I.size roots

path :: String -> String -> Term -> Val -> IO ()
path name model t i = do
  let (g,_) = P.prepare (compile True t)
      x = P.boundary zeroV i
      expected = forecast (SumWindow 65536 32) g x
      actual = scheduledForecast Always Scan 65536 32 g x
  unless (actual == expected) (fail (show (name,model,expected,actual)))
  putStrLn (intercalate "," ([name,model] ++ map show
    [attempts actual,checks actual,live actual,current actual,allowance actual]))

-- Single passes on the same prepared graph. Warm the native oracle
-- before either adapter and include generation of the visited terms.
adapter :: String -> String -> Term -> Val -> IO ()
adapter name model t i = do
  let (g,_) = P.prepare (compile True t)
      x = P.boundary zeroV i
      measure want mode = do
        performGC
        before <- allocated_bytes <$> getRTSStats
        start <- getCPUTime
        actual <- evaluate (scheduledForecast mode Scan 65536 32 g x)
        stop <- getCPUTime
        performGC
        after <- allocated_bytes <$> getRTSStats
        unless (actual == want) (fail (show (name,model,want,actual)))
        pure [show ((stop-start) `div` 1000),show (after-before)]
  want <- evaluate (forecast (SumWindow 65536 32) g x)
  full <- measure want Always
  delayed <- measure want OnRefresh
  putStrLn (intercalate "," ([name,model] ++ full ++ delayed))

-- Use the widest statically present map, including cold paths. Slot
-- sizes are controlled independently from program inputs.
report :: Bool -> String -> String -> Term -> Val -> IO ()
report timing name model t i = do
  let (g,_) = P.prepare (compile True t)
      scheduled = G.lastUse G.Reuse g
      keys = sites (R.programWith (const True) scheduled)
      layout = M.layout (M.prepare g)
      slots = M.slots layout
      key@(d,roots) = maximumBy (comparing width) keys
      frame = take slots (cycle [1,4,2,3,5])
      extra = take d (cycle [2,5,3])
      selected = extra ++ map (frame !!) (I.toList roots)
  unless (length keys == M.sites layout) (fail (name ++ " site count"))
  when (not timing && model == "step" && name /= "pulse") (comparePath t zeroV i)
  forM_ styles $ \style -> do
    saved <- either fail pure (parseTerm (printTerm "site" (term style key)))
    let sample@(_,flat) = P.prepare (compile True saved)
        interpreter = evalWith True saved
        arena x = case fst (P.raw flat 512 4 x) of
          Right y -> y
          Left failure -> error (show failure)
    forM_ [("zero",0,0),("skip",1,1),("refresh",1,0)] $ \(mode,a,k) -> do
      let state = W.State 12 k 24 10 2
          x = input 65536 32 3 a frame extra state
          want = W.step 65536 32 3 a selected state
          y = interpreter x
          row fields = putStrLn (intercalate "," ([name,model,show style,mode] ++ fields))
      unless (W.decode y == want && arena x == y) (fail (show (name,model,style,mode,want,y)))
      if timing then do
        host <- Bench.bench x interpreter
        machine <- Bench.bench x arena
        row (host ++ machine)
      else do
        e <- P.check sample x y
        let (z,cost) = measureTime Digits saved x
            (_,stats) = P.raw flat 512 4 x
            allocated = fromIntegral (M.pairCells stats + M.limbCells stats) - A.storage x
        unless (z == y) (fail "digits mismatch")
        unless (allocated == A.fresh e) (fail "unexpected dispatch allocation")
        -- Compare actual path costs with code containing no root
        -- projections. Keep the same input, including the full frame.
        when (style /= Eager && mode /= "refresh") $ do
          let empty = term style (0,I.empty)
              (g,_) = P.prepare (compile True empty)
              base = A.predict g x
              (_,baseline) = measureTime Digits empty x
          unless (costTime cost == costTime baseline &&
                  A.instructions e == A.instructions base && allocated == A.fresh base)
            (fail ("skip depends on root map " ++ show (name,model,style,mode)))
        row (map show [length keys,S.size (S.fromList keys),slots,width key,d,dagSize saved,
                       M.instructionCount flat] ++ map show [costTime cost,A.instructions e,allocated,
                       fromIntegral (M.collections stats)])

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  case args of
    [] -> do
      controls
      stressWith comparePath
      putStrLn "program,model,style,path,sites,distinct_keys,slots,roots,extra,dag,tape,digits_work,dispatch,fresh,gc512"
      benchmarks (report False)
    ["timing"] -> do
      putStrLn "program,model,style,path,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes"
      benchmarks (report True)
    ["paths"] -> do
      putStrLn "program,model,attempts,checks,peak,current,credit"
      benchmarks path
    ["adapter"] -> do
      putStrLn "program,model,always_ns,always_bytes,delayed_ns,delayed_bytes"
      benchmarks adapter
    _ -> fail "expected no arguments, paths, adapter or timing"
