module Main (main) where

import Control.Monad (forM_, unless, when)
import Data.List (intercalate)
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
  -- Importing the shipped Recursion module brings Layer into scope.
  -- The small interface tests supply their own methods and laws.
  let input src = bundle "Root" [("Root",src),("Util","data Box a = Box a; wrap = Box")]
                         [("Prelude",""),("Recursion","")]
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
      -- A small input can give the right answer even with the wrong
      -- loop bound. Inspect the sum certificate for each stated measure.
      measured src expected value = do
        reply <- run (input src)
        program <- checked reply
        let flags = [flag | (100,payload) <- map row (fromListV (sndV reply)),
                            (_:N 3:flag:_) <- [fromListV payload]]
        unless (flags == map N expected) (fail (src ++ " unexpected sum flags " ++ show flags))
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
      -- The caller supplies the list spine. Check every element with
      -- the specialized predicate, including heads beyond the first.
      let textCheck xs = unlines
            [ "scalar c = c <= 1114111 && (c < 55296 || c > 57343)"
            , "valid [] = True"
            , "valid (c:cs) = if scalar c then valid cs else False"
            , "check xs requires valid xs"
            , "check _ = True"
            , "step ((n,_),_) = (0,check " ++ xs ++ ")" ]
      expect (textCheck "[]") (pair 0 1)
      expect (textCheck "\"a longer literal\"") (pair 0 1)
      expect (textCheck "[0,55295,57344,1114111]") (pair 0 1)
      forM_ ["55296","57343","1114112","n"] $ \c ->
        reject 97 (textCheck ("[65," ++ c ++ ",66]"))
      -- Neither a different function on the same tail nor the same
      -- function on a different tree can reuse the tail's result.
      reject 97 (unlines
        [ "other [] = False"
        , "other (_:xs) = other xs"
        , "valid [] = True"
        , "valid (x:xs) = if x == 1 then valid xs else other xs"
        , "check xs requires valid xs"
        , "check _ = True"
        , "step _ = (0,check [0])" ])
      reject 97 (unlines
        [ "valid (PackFix []) = True"
        , "valid (PackFix (x:xs)) = if nonempty xs then valid x else case x of PackFix ys -> if nonempty ys then False else True"
        , "check xs requires valid xs"
        , "check _ = True"
        , "step _ = (0,check (PackFix [PackFix [PackFix [PackFix []]],PackFix []]))" ])
      expect factorial (pair 6 0)
      let split k = "f n decreasing n; f n = if n < " ++ k ++
                    " then n else f (n/2) + f (n-n/2); step ((n,_),_) = (f n,0)"
      measured (split "2") [1] (pair 3 0)
      -- At one, the two children still sum to the parent but the
      -- second call does not decrease.
      reject 90 (split "1")
      measured (unlines
        [ "f n decreasing n"
        , "f n = if n < 3 then n else f (n/3) + f (n-n/3)"
        , "step ((n,_),_) = (f n,0)" ]) [1] (pair 3 0)
      -- Exclusive arms share the same continuation. Count one call
      -- in the selected arm and another after the join.
      measured (unlines
        [ "f n decreasing n"
        , "f n = if n < 2 then 1 else (if n == 2 then f 1 else f (n-1)) + f 1"
        , "step ((n,_),_) = (f n,0)" ]) [1] (pair 3 0)
      measured (unlines
        [ "f n decreasing n"
        , "f n = if n < 2 then n else g (n/2) + g (n-n/2)"
        , "g n decreasing n"
        , "g n = if n < 2 then n else f (n-1) + f (n-1)"
        , "step ((n,_),_) = (f n,0)" ]) [0,0] (pair 3 0)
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
      let access = unlines ["import Recursion","interface Alternate t where",
                            "  get :: t -> Layer t t","  put :: Layer t t -> t"]
          oneWay = access ++ "  law trip z = z === put (get z)\n"
          aligned = "law aligned p x = put p (get p x) === x\nstep = snd"
      expect (oneWay ++ aligned) (pair 3 5)
      expect (oneWay ++ "law twice p x = put p (get p (put p (get p x))) === x\nstep = snd") (pair 3 5)
      reject 99 (access ++ aligned)
      reject 99 (oneWay ++ "law converse p x = get p (put p x) === x\nstep = snd")
      reject 99 (oneWay ++ "law mixed p q x = put p (get q x) === x\nstep = snd")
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
      -- Growth on a recursive path, directly and through a second definition.
      reject 91 "go k 0 = k 0; go k n = go (\\r -> k (r+1)) (n-1); step ((n,_),_) = (0,go (\\x -> x) n)"
      reject 91 $ unlines
        [ "wrap f x = f x"
        , "a f 0 = f 0"
        , "a f n = b (wrap f) (n-1)"
        , "b f n = a f n"
        , "step ((n,_),_) = (0,a (\\x -> x) n)" ]
      -- The first re-entry changes shape once, then hits the same key.
      -- Each sibling starts deeper than the last, even past twelve.
      let wrapped n = concat (replicate n "(wrap ") ++ "id" ++ replicate n ')'
          calls = ["walk id " ++ wrapped i ++ " n" | i <- [0..13]]
      expect (unlines
        [ "id x = x"
        , "wrap f x = f (x+1)"
        , "walk f g 0 = f 5"
        , "walk f g n = walk (wrap g) g (n-1)"
        , "step ((n,_),_) = (0,[" ++ intercalate "," calls ++ "])" ])
        (pairV zeroV (listV (map N [6..19])))
      reject 90 "loop n = if n == 0 then loop (n-1) else 0; step = snd"
      reject 99 "law wrong x y = x * y === x + y; step = snd"
      reject 96 "step ((n,_),_) = (assert (\\x -> x > 0) n,0)"
      -- Equal lengths do not imply equal trees, and a predicate on a
      -- branch is unavailable on its sibling.
      let numeric = "numeric x = withNat False (\\_ -> True) x\n"
      reject 96 (numeric ++ "step (_, (s,i)) = if numeric i then (s,0) else (assert numeric i,0)")
      reject 96 (numeric ++ "step (_, (s,i)) = if numeric i && spine s == spine i then (assert numeric s,0) else (s,0)")
      reject 96 "step (_, (s,i)) = if spine s == spine i then (s,assert (same s) i) else (s,i)"
      -- No library names distinguish the two list transformations.
      let transformed body = numeric ++ unlines
            [ "check [] = True"
            , "check (x:xs) = if numeric x then check xs else False"
            , "change [] = []"
            , "change (x:xs) = " ++ body ++ " : change xs"
            , "step (_, (s,PackFix xs)) = if check xs then (s,assert check (change xs)) else (s,[])" ]
      expect (transformed "prependLeaves x [PackFix []]") (pairV (N 3) (listV (replicate 5 (N 1))))
      reject 96 (transformed "PackFix [x]")
      let count k = unlines
            [ "walk a [] = a"
            , "walk a (_:xs) = walk (a+" ++ k ++ ") xs"
            , "step ((n,_),(_,i)) = case i of PackFix xs -> (0,assert (\\r -> r == n+spine i) (walk n xs))" ]
      expect (count "1") (pair 0 8)
      reject 96 (count "2")
      let gap k = "step ((n,m),_) = (0,assert (\\r -> r /= " ++ k ++ ") (5*n+7*m))"
      expect (gap "9") (pair 0 50)
      reject 96 (gap "10")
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
