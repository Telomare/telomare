-- Compile with experiments/LegacyCostProgram.hs and -main-is CoreBounds.
-- The generator sees only terms. All operations on input data are core terms.
module CoreBounds where

import Control.Monad (forM_, unless)
import System.Environment (getArgs)
import Core.Cost
import Core.CostProgram
import qualified LegacyCostProgram as Old
import Core.Eval (run)
import Core.Library
import Core.Term
import Core.Text
import Core.Value
boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

check :: Mode -> Term -> [Val] -> IO ()
check mode t inputs = do
  let code = compile True (wrapper mode t)
  forM_ inputs $ \x -> do
    let out = run code x
        (expected,c) = measure Reference t x
        cf = snd (measureFresh t x)
        reported = fstV (sndV out)
        stats = sndV (sndV out)
        number (N n) = n
        number _ = error "non-numeral result"
        bt = number $ fstV reported
        bs = number $ sndV reported
        p = number $ fstV stats
        a = number $ sndV stats
    unless (fstV out == expected && bt >= costTime c && bs >= costSpace c
            && min p a >= costSpace cf && (mode /= Scan || bt == costTime c))
      (error (show (mode,t,x,c,cf,reported,stats,fstV out)))

-- All workloads start from the real step boundary. Lists are built
-- during the step so their elements can be fresh and shared.
workload :: Term -> Term -> Term
workload item update = Snd >>> Pair Fst makeList >>> visit >>> scratch
  where
    stage ini step = Pair Fst ini >>> Repeat (go step)
    makeList = stage (Pair (Pair one one) Zero) (Pair Fst (Pair item Snd)) >>> Snd
    visit = Pair Fst (stage (Pair Snd Zero) update >>> Snd)
    scratch = Pair Snd (stage Zero (Pair one Id))

rev, partition, duplicate :: Term
rev = Pair (Fst >>> Snd) (Pair (Fst >>> Fst) Snd)
partition = Pair (Fst >>> Snd) (cond hd (Pair l (Pair hd r)) (Pair (Pair hd l) r))
  where hd = Fst >>> Fst; l = Snd >>> Fst; r = Snd >>> Snd
duplicate = Snd >>> Repeat (go (Pair Id Id))

suite :: IO ()
suite = do
  let atoms = [Id,Zero,Fst,Snd,one,swap]
      terms = atoms ++ [op f g | op <- [Pair,Comp], f <- atoms, g <- atoms] ++ map Repeat atoms
      bodies = terms ++ map go terms ++ map stop terms
      inputs = [boundary n s | n <- [N 0,N 1,N 4,listV [N 2,N 1]],
                              s <- [N 0,N 1,N 7,listV [N 3,N 1]]]
      tricky = map N [0,1,2,3,4,7,8,9,15,16,17,31,32,33,63,64,65] ++
               [listV (replicate k zeroV ++ [N 2]) | k <- [0..9]]
      extras = [Id, Snd, Snd >>> Snd, Snd >>> Snd >>> Snd, Snd >>> Snd >>> suc,
                Snd >>> Snd >>> suc >>> Snd, Snd >>> Snd >>> Pair Id Id,
                Snd >>> Repeat (stop Id), Snd >>> Repeat (go suc),
                Snd >>> Repeat (go Snd), Snd >>> Repeat (go (Repeat Id)),
                Snd >>> Repeat (go (cond Fst Id Snd))]
      xs = [boundary n v | n <- [N 0,N 3], v <- tricky]
      -- Deep zero prefixes that may or may not end in an ordinary pair.
      -- Exercise fresh tuple fields, including compressed intermediate state.
      seeds = [Id,Zero,Pair Zero Id,Pair one one,Pair Id Id,
               Pair (Pair Zero Id) (Pair one Id)]
      hd = Fst >>> Fst
      fanout = Pair (Fst >>> Snd)
        (Pair (Pair hd (Snd >>> Fst))
          (Pair (Pair hd (Snd >>> Snd >>> Fst)) (Pair hd (Snd >>> Snd >>> Snd))))
      updates = [rev,partition,fanout,Pair Fst (Pair Fst Snd),
                 Pair (Fst >>> Snd) (Pair (hd >>> Snd) Snd)]
      groups = [Snd >>> Pair Fst (Snd >>> seed) >>> Repeat (go update)
               | seed <- seeds, update <- updates]
      testInputs = [boundary fuel v | fuel <- [N 1,N 3,listV [N 1,N 2,N 1]], v <- tricky]
  forM_ [Prefix,Scan] $ \mode -> do
    forM_ bodies $ \h -> check mode (Snd >>> Repeat h) inputs
    forM_ extras $ \t -> check mode t xs
    forM_ groups $ \t -> check mode t testInputs
    forM_ allPrims $ \p -> check mode (Snd >>> primTerm p) inputs
    let t = costTerm mode (Snd >>> Repeat (go suc))
    parsed <- either fail pure (parseTerm (printTerm "cost" t))
    unless (parsed == canon t) (fail "cost file failed round trip")
    forM_ [boundary (N 2) (N 3),boundary (N 0) (listV [N 2])] $ \x -> do
      let fast = run (compile True t) x
      unless (fast == run (compile False parsed) x) (fail "bare-core result differs")
    putStrLn (show mode ++ " checks passed: " ++ show
      ((length bodies + length allPrims)*length inputs + length extras*length xs
       + length groups*length testInputs))
  putStrLn "workload,n,time,fresh,prefixTime,prefixFresh,scanTime,scanFresh,noGroupTime,noGroupFresh"
  forM_ [("shared",workload Fst rev),("distinct",workload (Pair one one) rev),
         ("partition",workload Fst partition),("dup",duplicate)] $ \(name,t) -> do
    let reportWith mode = run (compile True (costTerm mode t))
        prefix = reportWith Prefix
        scan = reportWith Scan
        noGroup = reportWith PrefixNoGroup
    forM_ [8,32,128] $ \n -> do
      let x = boundary (listV (replicate n (N 1))) (N 1)
          initial = costSpace (snd (measure Reference Id x))
          c = snd (measureFresh t x)
          row (P (N b) (N space)) = (b,space-initial)
          row other = error (show other)
          pfx = row (prefix x)
          scanned = row (scan x)
          base = row (noGroup x)
          reports = [pfx,scanned,base]
          stats = [costTime c,costSpace c] ++ concatMap (\(b,p) -> [b,p]) reports
          covers (b,p) = b >= costTime c && p >= costSpace c
      -- Avoid comparing the entire exponentially large unfolded value.
      unless (name == "dup" && n > 8) $ forM_ [Prefix,Scan] $ \m -> check m t [x]
      unless (all covers reports && fst scanned == costTime c) (fail (show stats))
      let freshPeak = snd pfx
      unless (name /= "dup" || freshPeak == costSpace c) (fail "duplication cap grew")
      unless (name `notElem` ["shared","partition"] || freshPeak < snd base)
        (fail "lost group precision")
      putStrLn (name ++ "," ++ show n ++ concatMap ((',' :) . show) stats)
  putStrLn "n,prefixWork,scanWork"
  let t = Snd >>> Snd >>> Snd
  forM_ [8,32,128,512,2048] $ \n -> do
    let x = boundary zeroV (N n)
        work m = costTime (snd (measureTime Digits (costTerm m t) x))
    putStrLn (show n ++ "," ++ show (work Prefix) ++ "," ++ show (work Scan))
  putStrLn "duplication,n,oldWork,prefixWork"
  forM_ [32,128,512,2048] $ \n -> do
    let x = boundary (listV (replicate n (N 1))) (N 1)
        work cp = costTime (snd (measureTime Digits cp x))
    putStrLn ("duplication," ++ show n ++ "," ++ show (work (Old.costProgram duplicate))
              ++ "," ++ show (work (costTerm Prefix duplicate)))

main :: IO ()
main = do
  args <- getArgs
  case args of
    [path] -> writeFile path (printTerm "cost" (costTerm Prefix (workload Fst rev)))
    _ -> suite
