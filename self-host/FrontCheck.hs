module Main (main) where

import Control.Monad (forM_, unless, when)
import System.Environment (getArgs)
import System.IO (BufferMode(..),hSetBuffering,stdout)
import Core.Value
import FrontReply
import SourceBundle
import StepChecks
import Surface.Compile (cIR, cErased, compileFile)
import Surface.Interp (interp)
import Surface.IR (ppProgram,progInsts)
import System.FilePath ((</>), (<.>))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  compiler <- loadStep "self-host/FrontMain.surface"
  options <- getArgs
  let input src = bundle "Root" [("Root",src),("Util","data Box a = Box a; wrap = Box")] [("Prelude","")]
      runWith program x = do
        result <- either fail pure (interp program (boundary zeroV x))
        unless (not (isZero result) && isZero (fstV result)) (fail "bad compiler state")
        pure (sndV result)
      run = runWith (cIR compiler)
      checked reply = either fail pure (decodeProgram reply)
      execute program value = do
        actual <- either fail pure (interp program (boundary (N 3) (N 5)))
        unless (actual == value) (fail (show actual ++ " expected " ++ show value ++ "\n" ++ ppProgram program))
      expect src value = do
        putStrLn src
        program <- run (input src) >>= checked
        execute program value
      reject k src = do
        reply <- run (input src)
        unless (fstV reply == N 2 && map (fst . row) (fromListV (sndV reply)) == [80,k])
          (fail (src ++ " expected " ++ show k ++ " got " ++ diagnostic reply))
      pair a b = pairV (N a) (N b)
      factorial = "step ((n,_),_) = (f n,0); f n decreasing n; f 0 = 1; f n = n * f (n-1)"
      looping = "loop x = loop x; step = snd"
  case options of
    [] -> do
      let swap = "step (_, (s,i)) = (i,s)"
      result <- runBoth compiler swap (input swap)
      either fail (const (pure ())) (decodeProgram result)
      expect swap (pair 5 3)
      expect "import Util; step ((n,_),_) = case wrap n of Box x -> (x+1,True)" (pair 4 1)
      expect "step ((n,m),_) = if m == 0 then (0,0) else (n/m,n%m)" (pair 0 3)
      expect "count 0 = 0; count n = 1 + count (n-1); step ((n,_),_) = (count n,0)" (pair 3 0)
      expect "step (_,(_,PackFix xs)) = (size xs,0); size [] = 0; size (_:xs) = 1 + size xs" (pair 5 0)
      expect "step (_, (s,i)) = (same i s,withNat 0 (\\n -> n+1) i)" (pair 0 6)
      expect "law identity n = n + 0 == n; step = snd" (pair 3 5)
      expect "first :: NonEmpty Nat -> Nat; first (x:_) = x; step ((n,_),_) = (first [n],0)" (pair 3 0)
      reject 94 "first (x:_) = x; step _ = (first [],0)"
      reject 93 "divide x = 12 % x; step _ = (divide 0,0)"
      expect factorial (pair 6 0)
      expect "step ((n,_),_) = (f n,0); f 0 = 1; f n = g (n-1); g 0 = 2; g n = f (n-1)" (pair 2 0)
      expect "step ((n,_),_) = let f x = x+1 in (f n,f (f n))" (pair 4 5)
      expect "step ((n,m),_) = (f n (m+1),0); f x y requires y > 0; f x y = x/y" (pair 0 0)
      expect "step ((n,_),_) = let keep x = x; go 0 = n; go i = go (i-1) in (keep n,go n)" (pair 3 3)
      expect "law distribute x y z = x * (y + z) === x * y + x * z; step = snd" (pair 3 5)
      expect (unlines ["data Tree = Leaf Nat | Branch Tree Tree",
                       "total t = descend (structure Tree) visit t ()",
                       "visit _ _ (L n) _ = n",
                       "visit _ call (R (a,b)) arg = call a arg + call b arg",
                       "step ((n,m),_) = (total (Branch (Leaf n) (Leaf m)),0)"]) (pair 8 0)
      let unit = unlines ["interface UnitOp a where","  unit :: a","  op :: a -> a -> a",
                          "  law left x = op unit x === x","id x = x"]
      expect (unit ++ "law pointwise m = op m (unit m) === id\nstep = snd") (pair 3 5)
      reject 99 (unit ++ "law mixed m n x = op m (unit n) x === x\nstep = snd")
      reject 99 (unit ++ "law right m x = op m x (unit m) === x\nstep = snd")
      let iface = unlines ["interface Op a where","  op :: a -> a","  law unchanged x = op x === x",
                           "implementation natOp :: Op Nat where"]
      expect (iface ++ "  op x = x\nstep ((n,_),_) = (op natOp n,0)") (pair 3 0)
      reject 99 (iface ++ "  op x = x+1\nstep = snd")
      reject 67 "interface Op a where\n  op :: Nat -> Nat\nstep = snd"
      reject 68 "interface Op a where\n  op :: a -> a\n  law missing x = f x === x\nstep = snd"
      reject 14 "helper = snd"
      reject 97 "step ((n,m),_) = (f n m,0); f x y requires y > 0; f x y = x/y"
      reject 90 "f n decreasing n; f n = f n; step = snd"
      reject 90 "f n = g n; g n = f n; step = snd"
      reject 93 "step ((n,m),_) = (n/m,0)"
      reject 90 looping
      reject 90 "loop n = if n == 0 then loop (n-1) else 0; step = snd"
      reject 99 "law wrong x y = x * y === x + y; step = snd"
      reject 96 "step ((n,_),_) = (assert (\\x -> x > 0) n,0)"
      reject 99 "law wrong x = x + 1 == x; step = snd"
      reject 99 "law wrong = 1; step = snd"
      reject 98 "f x ensures \\y -> y > x; f x = x; step = snd"
      putStrLn "Verified and executed first-order programs"
    ["--prelude"] -> do
      let src = "step ((n,_),_) = (combine addition n 1,length (fmap listOps succ [1,2,3]))"
          request = bundle "Root" [("Root",src)] (take 1 libraryFiles)
      program <- runWith (cErased compiler) request >>= checked
      execute program (pair 4 3)
      putStrLn "Verified the shipped Prelude and executed its operations"
    [mode] | mode == "--self" || mode == "--rebuild" -> do
      files <- readSources "self-host"
      let request = bundle "FrontMain" files libraryFiles
      output <- runWith (cErased compiler) request
      program <- checked output
      putStrLn ("Verified compiler with " ++ show (length (progInsts program)) ++ " instances")
      compiled <- runWith program (input factorial) >>= checked
      execute compiled (pair 6 0)
      bad <- runWith program (input looping)
      unless (fstV bad == N 2 && map (fst . row) (fromListV (sndV bad)) == [80,90])
        (fail "the emitted compiler failed to reject a loop")
      putStrLn "The emitted compiler compiled factorial and rejected a loop"
      when (mode == "--rebuild") $ do
        rebuilt <- runWith program request
        _ <- checked rebuilt
        unless (output == rebuilt) (fail "first-order artifacts differ")
        putStrLn "The emitted compiler reproduced its complete first-order output"
    "--examples":names -> do
      let dir = "examples/surface"
          samples = [zeroV,N 2,listV [N 1,N 3,N 5],pair 2 1]
      files <- readSources dir
      forM_ names $ \name -> do
        putStrLn name
        expected <- compileFile (dir </> name <.> "surface") >>= either fail pure
        program <- runWith (cErased compiler) (bundle name files libraryFiles) >>= checked
        forM_ samples $ \value -> do
          let x = boundary (N 2) value
          want <- either fail pure (interp (cErased expected) x)
          got <- either fail pure (interp program x)
          unless (got == want) (fail (show (value,got,want)))
    _ -> forM_ options $ \src -> do
      result <- run (bundle "Root" [("Root",src)] libraryFiles)
      either fail (putStr . ppProgram) (decodeProgram result)
