module ReturnStudy where

import BlockPrediction
import qualified BlockStudy as B
import qualified ChildStudy as C
import Control.Monad
import Core.Term
import Core.Value
import qualified CutStudy as K
import qualified DemandStudy as D
import Data.Bits (bit)
import qualified JointStudy as J
import qualified ProfileStudy as P
import qualified PrefixStudy as X
import qualified RepeatStudy as R
import qualified StateStudy as T
import System.Environment
import System.IO

modes :: [Mode]
modes = [PrefixLeft,RelayState,RelayNested,RelayReady,RelaySplit,RelayBuilt,RelayLean]

extra :: [(String,Term,Val,Val)]
extra = X.extra ++
  [("continue",R.loop keep,N 12,pairV xs xs),
   ("nestedReturn",R.loop nested,N 12,pairV xs xs),
   ("stopWide",R.loop finish,N 3,pairV zeroV (N (bit 128))),
   ("seedZero",seeded finish,zeroV,xs),
   ("seedOne",seeded finish,N 1,xs),
   ("seedNested",seeded nested,N 12,xs),
   ("seedStop",seeded finish,N 3,zeroV)]
  where xs = listV (replicate 16 (N 1))

keep,nested,finish :: Term
keep = cond Fst (go (Pair Snd Fst)) (go (Pair Fst Snd))
nested = cond Fst (stop Snd) (cond Snd (stop Fst) (go (Pair Snd Fst)))
finish = cond Fst (stop Snd) (go (Pair Snd Fst))

-- Build the seed explicitly, so both child descriptions are available.
seeded :: Term -> Term
seeded body = Snd >>> Pair Fst (Pair Snd Snd) >>> Repeat body

edges :: [(Term,[(Val,Val)])]
edges = [(t >>> Pair Snd Fst,inputs) |
  t <- [R.loop finish,R.loop nested,seeded nested,
        R.loop (cond Fst (Pair Snd (Pair Snd Fst)) (Pair Fst (Pair Snd Fst)))]]
  where
    vals = [zeroV,N 1,N (bit 64),listV [N 1,N 2]]
    inputs = [(N n,pairV a b) | a <- vals,b <- vals,n <- [0,1,3]]

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  compiled <- P.jobs
  let source = compiled ++ [("reverse" ++ show n,t,s,listV (map N [1..n])) |
                  ("reverse",t,s,_) <- compiled,n <- [0,1,32]]
      probes = K.guards ++ J.skew ++ D.mixed ++ extra
      report f = forM_ (K.jobs ++ probes ++ source) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      R.controlsWith (drop 1 modes) (edges ++ T.extra ++ [(t,[(s,i)]) | (_,t,s,i) <- probes])
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["profile"] -> P.report modes (probes ++ source)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing, profile or space"
