module LinkStudy where

import BlockPrediction
import qualified BlockStudy as B
import qualified FlatStudy as F
import qualified ChildStudy as C
import Control.Monad
import Core.Value
import Core.Term
import qualified CutStudy as K
import qualified DemandStudy as D
import Data.Bits (bit)
import qualified JointStudy as J
import qualified ProfileStudy as P
import qualified ReturnStudy as X
import qualified RepeatStudy as R
import qualified StateStudy as T
import System.Environment
import System.IO

modes :: [Mode]
modes = [QuickHeads,LagFuel,LinkFuel]

-- Try the same list, a one-link delay, and an independent fuel.
seeded :: Term -> Term -> Term
seeded f body = Snd >>> Pair f (Pair Snd Zero) >>> Repeat body

step,replace :: Term
step = cond Fst (stop Snd) (go (Pair (Fst >>> Snd) (Pair (Fst >>> Fst) Snd)))
replace = cond Fst (stop Snd) (cond Snd (go (Pair one one)) (go (Pair (Fst >>> Snd) one)))

inputs :: [Val]
inputs = [zeroV,N 1,N 3,listV [N 2,N 1],pairV (N 1) (N 3)] ++ map snd F.lists

edges :: [(Term,[(Val,Val)])]
edges = wide ++ [(seeded f b,[(s,i) | s <- [zeroV,N 2,N (bit 64)],i <- inputs]) |
         f <- [Snd,Pair Zero Snd,Pair Fst Snd,Pair Snd Fst,Fst],b <- [step,replace]]
  where
    -- Cross a limb boundary, then stop before exhausting numeric fuel.
    once = cond Snd (go (Pair (Fst >>> Snd) one)) (stop Fst)
    wide = [(seeded f once,[(zeroV,i) | e <- [64,128],n <- [bit e,bit e+1],
                             i <- [N n,pairV (N 1) (N n)]]) |
            f <- [Snd,Pair Zero Snd,Pair one Snd]]

extra :: [(String,Term,Val,Val)]
extra = [(name ++ suffix,seeded f step,N 3,i) |
         (name,f) <- [("same",Snd),("delay",Pair Zero Snd),("extraHead",Pair Fst Snd),("independent",Fst)],
         (suffix,i) <- [("List",listV (map N [1..32])),("Nested",listV (replicate 16 (pairV oneV (N 4)))),
                        ("Number",N 12)]]
  where oneV = N 1

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  compiled <- P.jobs
  let source = compiled ++ [("reverse" ++ show n,t,s,listV (map N [1..n])) |
                  ("reverse",t,s,_) <- compiled,n <- [0,1,32]] ++
               [("rev_" ++ name,t,s,v) | ("reverse",t,s,_) <- compiled,(name,v) <- F.lists]
      probes = K.guards ++ J.skew ++ D.mixed ++ X.extra ++ extra
      report f = forM_ (K.jobs ++ probes ++ source) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      R.controlsWith (drop 1 modes) (edges ++ F.edges ++ X.edges ++ T.extra ++ [(t,[(s,i)]) | (_,t,s,i) <- probes])
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["scale"] -> P.report [QuickHeads,LinkFuel]
      [(name ++ show n,t,s,listV (map N xs)) | ("reverse",t,s,_) <- compiled,
       n <- [32,63,64,96,128], (name,xs) <- [("ascending",[1..n]),("unit",replicate (fromIntegral n) 1)]]
    ["profile"] -> P.report modes (probes ++ source)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing, profile, scale or space"
