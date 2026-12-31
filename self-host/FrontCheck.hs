module Main (main) where

import Control.Monad (forM_, unless, when)
import Data.List (intercalate)
import System.Environment (getArgs)
import System.IO (BufferMode(..),hSetBuffering,stdout)
import Runtime.Value
import FrontReply
import SourceBundle
import StepChecks
import Surface.Compile (cIR, cErased, compileFile)
import Surface.Interp (interp)
import Surface.IR (ppProgram,progInsts)
import System.FilePath ((</>), (<.>))

-- A failed inner certificate must reopen earlier choices. Keep the first
-- complete assignment that works and reject an empty row even mid-search.
checkRankSearch :: IO ()
checkRankSearch = do
  client <- loadClient "self-host/Ranks.tel"
    [ "import IR", "import Ranks", "import Tokens"
    , "step _ ="
    , "  let inst i ps = Instance i [] (Pos 1 1) ps (Block [] zero) Nothing"
    , "      first = inst 1 [10]"
    , "      second = inst 2 [20]"
    , "      finish [(2,ChildOf 20),(1,SpineOf 10)] = Just 1"
    , "      finish [(2,SpineOf 20),(1,SpineOf 10)] = Just 2"
    , "      finish _ = Nothing"
    , "      best = solveRanks choices finish [first,second] []"
    , "      missing = solveRanks choices Just [first,inst 3 [],second] []"
    , "  in (0,if isNothing missing then fromMaybe 0 best else 3)" ]
  result <- runBoth client "rank search" zeroV
  unless (result == N 1) (fail "rank search skipped a row or lost candidate order")

-- x and y each cost 22 * 23 including the implicit lower bound.
-- Projecting x first exposes a contradiction. Choosing y by register
-- number instead leaves 21 * 23 copies of z >= 1 plus the 45 other
-- rows, exhausting the 512-row limit before we get to x.
checkProjectionOrder :: IO ()
checkProjectionOrder = do
  client <- loadClient "self-host/Linear.tel"
    [ "import Linear"
    , "step _ ="
    , "  let x = variable 3"
    , "      y = variable 1"
    , "      z = variable 2"
    , "      zero = constant 0"
    , "      bounds lo hi = append (replicate 21 lo) (replicate 23 hi)"
    , "      xs = bounds (strictly x zero) (atLeast zero x)"
    , "      ys = bounds (strictly y z) (atLeast (times 2 z) y)"
    , "  in (0,if refuted (concat [xs,ys,[strictly z zero]]) then 1 else 0)" ]
  result <- runBoth client "projection order" zeroV
  unless (result == N 1) (fail "lost the first minimum-cost projection")

-- A trial goal and two sibling extensions must leave the shared graph
-- intact. Check the same rows with the lower bound inserted last.
checkDifferenceBounds :: IO ()
checkDifferenceBounds = do
  client <- loadClient "self-host/Linear.tel"
    [ "import Linear"
    , "step _ ="
    , "  let x = variable 0"
    , "      y = variable 1"
    , "      z = variable 2"
    , "      edges = [strictly y x,atLeast (plus z (constant 2)) y]"
    , "      lower = atLeast x (constant 5)"
    , "      base = extend unconstrained edges"
    , "      left = extend base [lower]"
    , "      right = extend base [atLeast (constant 0) z]"
    , "      check path = impliesRow path (atLeast z (constant 4)) &&"
    , "                   not (impliesRow path (strictly z (constant 4)))"
    , "      cycle = extend base [atLeast x y]"
    , "      balanced = extend base [atLeast (plus x (constant 1)) y]"
    , "      mixed = extend left [atLeast (times 2 z) (plus y (constant 5)),atLeast (constant 5) z]"
    , "      ok = check left && check (extend unconstrained (lower:edges)) &&"
    , "           inconsistent cycle && not (inconsistent balanced) &&"
    , "           not (inconsistent right) && not (impliesRow base lower) &&"
    , "           inconsistent mixed"
    , "  in (0,if ok then 1 else 0)" ]
  result <- runBoth client "difference bounds" zeroV
  unless (result == N 1) (fail "incorrect incremental difference bounds")

-- Observe the requested proofs before any of them can fail. In particular,
-- a safe use of a signed function can't tell us if its own proof ran.
checkRequests :: IO ()
checkRequests = do
  client <- loadClient "self-host/FrontMain.tel"
    [ "import Bindings", "import CheckModules", "import Link", "import ProofRoots"
    , "import SourceRequest", "import Tokens"
    , "label (CheckLaw BooleanTest) = \"boolean\""
    , "label (CheckLaw ClientEquation) = \"equation\""
    , "label (CheckLaw ProviderEquation) = \"provider\""
    , "label CheckMethod = \"method\""
    , "label CheckSignature = \"signature\""
    , "label CheckHeader = \"header\""
    , "label CheckConstant = \"constant\""
    , "label CheckCycle = \"cycle\""
    , "describe (Request why _ _ d) = case bindingPos d of"
    , "  Pos line col -> (line,col,line,label why)"
    , "inspect name files = case inferBundle name files of"
    , "  Left issue -> reportIssue issue"
    , "  Right modules -> case link modules of"
    , "    Left e -> reportIssue (name,e)"
    , "    Right world -> case traverseEither (\\m -> bindRight (proofRoots m) (requests world)) modules of"
    , "      Left e -> reportIssue (name,e)"
    , "      Right groups -> (0,map describe (concat groups))"
    , "step (_,(_,input)) = (0,requestBundle inspect input)" ]
  let src = unlines
        [ "export (divide, step)"
        , "ordinary x = x"
        , "signed :: Nat -> Nat"
        , "signed x = if x == 0 then 0 else signed (x - 1)"
        , "guarded n requires n > 0"
        , "guarded n = 10 % n"
        , "spin x = spin x"
        , "constant = 3"
        , "bad n = 12 % 0"
        , "wrapped n = let q = 1 in 12 % 0"
        , "hidden n = n > 2"
        , "divide n m = if hidden n then 10 % m else 0"
        , "law test x = x + 0 == x"
        , "law identity x = x + 0 === x"
        , "interface Op a where"
        , "  op :: a -> a"
        , "  law unchanged x = op x === x"
        , "implementation natOp :: Op Nat where"
        , "  op x = x"
        , "alias = spin"
        , "cycle = cycle"
        , "step (_, (s,_)) = (s,signed 2)" ]
      input = bundle "Root" [("Root",src)] [("Prelude","")]
      -- Generated provider equations and method bindings follow the
      -- ordinary source bindings, regardless of their source positions.
      -- An inherited law fails because of the implementation, so report it there.
      expected = [(4,"signature"),(6,"header"),(8,"constant"),
                  (13,"boolean"),(14,"equation"),(20,"constant"),(21,"cycle"),
                  (18,"provider"),(19,"method")]
  result <- either fail pure (interp (cIR client) (boundary zeroV input))
  let reply = sndV result
      actual = [(line,decodeText reason) | (line,reason) <- map row (fromListV (sndV reply))]
  unless (not (isZero result) && isZero (fstV reply)) (fail (diagnostic reply))
  unless (actual == expected) (fail ("unexpected proof requests " ++ show actual))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  compiler <- loadStep "self-host/FrontMain.tel"
  options <- getArgs
  -- Importing the shipped Recursion module brings Layer into scope.
  -- The small interface tests supply their own methods and laws. A law of
  -- a map refers to the two helpers of the Prelude.
  let input src = bundle "Root" [("Root",src),("Util","data Box a = Box a; wrap = Box")]
                         [("Prelude","id x = x; compose f g x = f (g x)"),("Recursion","")]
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
      measured src expected value = do
        reply <- run (input src)
        program <- checked reply
        let orders = [slot | (100,payload) <- map row (fromListV (sndV reply)),
                            (_:N 3:slot:_) <- [fromListV payload]]
        unless (orders == replicate expected zeroV) (fail (src ++ " unexpected stated ranks " ++ show orders))
        execute program value
      reject k src = do
        reply <- run (input src)
        unless (fstV reply == N 2 && map (fst . row) (fromListV (sndV reply)) == [80,k])
          (fail (src ++ " expected " ++ show k ++ " got " ++ diagnostic reply))
      pair a b = pairV (N a) (N b)
      factorial = "step ((n,_),_) = (f n,0); f n decreasing n; f 0 = 1; f n = n * f (n-1)"
      looping = "loop x = loop x; step (_, (s,i)) = (s,loop i)"
  case options of
    [] -> do
      checkRankSearch
      checkProjectionOrder
      checkDifferenceBounds
      checkRequests
      let swap = "step (_, (s,i)) = (i,s)"
      result <- runBoth compiler swap (input swap)
      either fail (const (pure ())) (decodeProgram result)
      expect swap (pair 5 3)
      expect "import Util; step ((n,_),_) = case wrap n of Box x -> (x+1,True)" (pair 4 1)
      -- The callbacks have identical private names and source positions.
      -- Queued instances must retain distinct keys and defining scopes.
      let side name amount = unlines
            [ "export (" ++ name ++ ")"
            , "bump x = x + " ++ amount
            , "inner x = bump x"
            , name ++ " = inner" ]
          root = unlines
            [ "import A", "import B"
            , "bump x = x + 9"
            , "walk f 0 = 0"
            , "walk f n = f (walk f (n-1))"
            , "step ((n,m),_) = (walk left n,walk right m)" ]
          modules = [("Root",root),("A",side "left" "2"),("B",side "right" "3")]
      linked <- run (bundle "Root" modules [("Prelude","")]) >>= checked
      execute linked (pair 6 15)
      expect "step ((n,m),_) = if m == 0 then (0,0) else (n/m,n%m)" (pair 0 3)
      expect "count 0 = 0; count n = 1 + count (n-1); step ((n,_),_) = (count n,0)" (pair 3 0)
      expect "step (_,(_,PackFix xs)) = (size xs,0); size [] = 0; size (_:xs) = 1 + size xs" (pair 5 0)
      expect "step (_, (s,i)) = (same i s,withNat 0 (\\n -> n+1) i)" (pair 0 6)
      expect "law identity n = n + 0 == n; step = snd" (pair 3 5)
      expect "first :: NonEmpty Nat -> Nat; first (x:_) = x; step ((n,_),_) = (first [n],0)" (pair 3 0)
      reject 94 "first (x:_) = x; step _ = (first [],0)"
      -- The extra element must be present even for an empty input.
      let scan base = unlines ["first :: NonEmpty Nat -> Nat","first (x:_) = x",
            "prefix z [] = " ++ base,"prefix z (_:xs) = z : prefix (z+1) xs",
            "step (_, (s,PackFix xs)) = (s,first (prefix 7 xs))"]
      expect (scan "[z]") (pair 3 7)
      reject 94 (scan "[]")
      -- The first call has a singleton. Every recursive update must
      -- preserve the upper bound, even after the input length saturates.
      let update expr = unlines ["walk f ys [] = ys",
            "walk f ys (x:xs) = walk f (f ys x) xs",
            "step (_, (s,PackFix xs)) = (s,walk (\\ys _ -> case ys of [] -> []; [x] -> " ++ expr ++ ") [s] xs)"]
      expect (update "[]") (pair 3 0)
      reject 92 (update "[x,x]")
      reject 96 (update "[assert (\\_ -> False) x]")
      -- An explicit promise cannot assume this step's initial value.
      reject 92 (unlines ["walk :: List a -> List b -> List a", "walk ys [] = ys",
            "walk ys (_:xs) = walk (case ys of [] -> []; [x] -> []) xs",
            "step (_, (s,PackFix xs)) = (s,walk [s] xs)"])
      let second initial = unlines ["rev ys [] = ys","rev ys (x:xs) = rev (x:ys) xs",
            "step (_, (s,PackFix xs)) = case rev " ++ initial ++ " xs of _:v:_ -> (s,v)"]
      expect (second "[s,s]") (pair 3 0)
      reject 92 (second "[s]")
      reject 93 "divide x = 12 % x; step _ = (divide 0,0)"
      expect "bad x = x % 0; step = snd" (pair 3 5)
      reject 93 "bad x = x % 0; step _ = (bad 1,0)"
      reject 97 "use rank x requires rank x < 5; use rank x = x; step = snd"
      let guarded divisor = unlines ["export (divide)","hidden n = n > 2",
                                    "divide n m = if hidden n then 10 % " ++ divisor ++ " else 0",
                                    "step = snd"]
      expect (guarded "m") (pair 3 5)
      reject 79 (unlines ["export (divide)", "hidden n = n > 2",
                         "divide n m requires hidden n", "divide n m = m", "step = snd"])
      expect (guarded "n") (pair 3 5)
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
      -- Dynamic iteration survives specialization as a recursive group.
      -- The inspection format names the selected outer register.
      let nested = unlines
            [ "times 0 f x = x", "times j f x = times (j-1) f (f x)"
            , "walk 0 m x = x+1", "walk n m x = times m (walk (n-1) m) x"
            , "step ((n,m),_) = (walk n m 0,0)" ]
      nestedReply <- run (input nested)
      nestedProgram <- checked nestedReply
      let outer = [slot | (100,payload) <- map row (fromListV (sndV nestedReply)),
                          (_:N 4:slot:_) <- [fromListV payload]]
      unless (length outer == 2) (fail ("unexpected nested orders " ++ show outer))
      execute nestedProgram (pair 125 0)
      measured (split "2") 1 (pair 3 0)
      -- At one, the two children still sum to the parent but the
      -- second call does not decrease.
      reject 90 (split "1")
      measured (unlines
        [ "f n decreasing n"
        , "f n = if n < 3 then n else f (n/3) + f (n-n/3)"
        , "step ((n,_),_) = (f n,0)" ]) 1 (pair 3 0)
      -- Exclusive arms share the same continuation. Count one call
      -- in the selected arm and another after the join.
      measured (unlines
        [ "f n decreasing n"
        , "f n = if n < 2 then 1 else (if n == 2 then f 1 else f (n-1)) + f 1"
        , "step ((n,_),_) = (f n,0)" ]) 1 (pair 3 0)
      measured (unlines
        [ "f n decreasing n"
        , "f n = if n < 2 then n else g (n/2) + g (n-n/2)"
        , "g n decreasing n"
        , "g n = if n < 2 then n else f (n-1) + f (n-1)"
        , "step ((n,_),_) = (f n,0)" ]) 2 (pair 3 0)
      expect "step ((n,_),_) = (f n,0); f 0 = 1; f n = g (n-1); g 0 = 2; g n = f (n-1)" (pair 2 0)
      expect "step ((n,_),_) = let f x = x+1 in (f n,f (f n))" (pair 4 5)
      expect "step ((n,m),_) = (f n (m+1),0); f x y requires y > 0; f x y = x/y" (pair 0 0)
      expect "step ((n,_),_) = let keep x = x; go 0 = n; go i = go (i-1) in (keep n,go n)" (pair 3 3)
      expect "law distribute x y z = x * (y + z) === x * y + x * z; step = snd" (pair 3 5)
      -- Numeric equality must see the same factors as structural equality.
      let square rhs = "law square x y = (x+y)*(x+y) == " ++ rhs ++ "; step = snd"
      expect (square "x*x + 2*x*y + y*y") (pair 3 5)
      reject 99 (square "x*x + y*y")
      reject 99 (square "x*x + 3*x*y + y*y")
      -- Both constants exceed the expansion budget. Two failed
      -- normalizations must never constitute a proof of equality.
      reject 99 "law wrong x y = 17*x*y == 18*x*y; step = snd"
      expect (unlines ["data Tree = Leaf Nat | Branch Tree Tree",
                       "total t = descend (structure Tree) visit t ()",
                       "visit _ _ (L n) _ = n",
                       "visit _ call (R (a,b)) arg = call a arg + call b arg",
                       "step ((n,m),_) = (total (Branch (Leaf n) (Leaf m)),0)"]) (pair 8 0)
      let action = unlines
            [ "interface Action t where", "  act :: (a -> b) -> t a -> t b"
            , "  law noop v = v === act id v"
            , "  law through v g f = act (compose g f) v === act g (act f v)" ]
          tree left right = action ++ unlines
            [ "data Tree f a = Tip (f a) | Fork (Tree f a) (Tree f a)"
            , "walk :: Action f -> Action f -> (a -> b) -> Tree f a -> Tree f b"
            , "walk m n h (Tip x) = Tip (act m h x)"
            , "walk m n h (Fork l r) = Fork (walk " ++ left ++ ") (walk " ++ right ++ ")"
            , "tree :: Action f -> Action f -> Action (Tree f)"
            , "tree m n = implementation", "  act = walk m n", "step = snd" ]
      expect (tree "m n h l" "m n h r") (pair 3 5)
      reject 99 (tree "n m h l" "m n h r")
      reject 99 (tree "m n h r" "m n h l")
      reject 99 (tree "m n h l" "m n h l")
      let lists = action ++ unlines
            [ "walk _ [] = []", "walk f (x:xs) = f x : walk f xs"
            , "implementation lists :: Action List where", "  act = walk"
            , "eq _ [] [] = True", "eq f (x:xs) (y:ys) = f x y && eq f xs ys"
            , "eq _ _ _ = False" ]
          comparison body = lists ++ "law test xs = " ++ body ++ "\nstep = snd"
      expect (lists ++ unlines
        [ "data Rows a = Rows (List (List a))"
        , "implementation rows :: Action Rows where"
        , "  act f (Rows xs) = Rows (act lists (act lists f) xs)"
        , "step = snd" ]) (pair 3 5)
      expect (comparison "eq (==) (act lists id xs) xs") (pair 3 5)
      reject 99 (comparison "eq (<) xs xs")
      reject 99 (comparison "eq (==) (act lists (\\x -> x + 1) xs) xs")
      reject 99 (comparison "eq (==) (0:xs) (1:xs)")
      let unit = unlines ["interface UnitOp a where","  unit :: a","  op :: a -> a -> a",
                          "  law left x = op unit x === x","id x = x"]
      expect (unit ++ "law pointwise m = op m (unit m) === id\nstep = snd") (pair 3 5)
      reject 99 (unit ++ "law mixed m n x = op m (unit n) x === x\nstep = snd")
      reject 99 (unit ++ "law right m x = op m x (unit m) === x\nstep = snd")
      let unital = unlines ["interface U a where","  e :: a","  op :: a -> a -> a",
                           "  law left x = op e x === x","  law right x = op x e === x"]
      expect (unital ++ "law pair m n x y = (op m (e m) x,op n y (e n)) === (x,y)\nstep = snd") (pair 3 5)
      reject 99 (unital ++ "law assoc m x y z = op m (op m x y) z === op m x (op m y z)\nstep = snd")
      -- The implicit argument of a pointwise equation has the same
      -- shape as an explicit input, including under another product.
      let productLaw body = unital ++ unlines
            [ "id x = x", "paired :: U a -> U b -> U (a,b)"
            , "paired m n = implementation", "  e = (e m,e n)"
            , "  op (a,b) (x,y) = (op m a x,op n b y)"
            , "left m = op m (e m)", "law built m n p = " ++ body, "step = snd" ]
      expect (productLaw "left (paired (paired m n) p) === id") (pair 3 5)
      reject 99 (productLaw "op (paired (paired m n) p) (e (paired (paired n m) p)) === id")
      let pointwise body = "id x = x; law compare = " ++ body ++ "; step = snd"
      expect (pointwise "id === (\\(x,y) -> (x,y))") (pair 3 5)
      reject 99 (pointwise "id === (\\(x,y) -> (x,x))")
      expect (pointwise "(\\_ (x,y) -> (x,y)) === (\\_ -> id)") (pair 3 5)
      reject 99 (pointwise "(\\(x,y) _ -> (x,y)) === (\\_ (x,y) -> (x,y))")
      let payload rhs = unital ++ unlines
            [ "data Two a b = Two a b", "id x = x", "copy (Two x y) = Two x y"
            , "law rebuild = copy === id"
            , "implementation closed :: U (Two Nat Nat) where", "  e = Two 0 1"
            , "  op (Two x y) (Two u v) = Two (x+u) " ++ rhs, "step = snd" ]
      expect (payload "(y*v)") (pair 3 5)
      reject 99 (payload "y")
      -- A variable on the left of a rewrite has no selector fixing its
      -- type. The same rule may relate x and y only on its own carrier.
      let singleton = unlines ["interface Singleton a where","  unique :: a",
                               "  law singleton x = x === unique"]
      expect (singleton ++ "law good m x y requires x === unique m, y === unique m = x === y\nstep = snd") (pair 3 5)
      reject 99 (singleton ++ "law wrong m x y requires unique m === unique m = x === y\nstep = snd")
      -- Even a reflexive goal must have the right carrier. The
      -- implementation can occur anywhere in the argument list.
      let reflexive guard = singleton ++ "law test x m requires " ++ guard ++ " = x === x\nstep = snd"
      expect (reflexive "x === unique m") (pair 3 5)
      reject 99 (reflexive "unique m === unique m")
      let relation = unlines
            [ "interface Relation a where", "  rel :: a -> a -> Bool"
            , "  law antisymmetric x y requires rel x y === True, rel y x === True = x === y"
            , "  law chain x y z requires rel x y === True, rel y z === True = rel x z === True" ]
          relationLaw params guards result = relation ++ "law test " ++ params ++ " requires " ++
            guards ++ " = " ++ result ++ "\nstep = snd"
          both second = relationLaw "m x y" ("True === rel m x y, " ++ second) "x === y"
      expect (both "rel m y x === True") (pair 3 5)
      expect (relationLaw "m x y z" "rel m x y === True, rel m y z === True"
        "rel m x z === True") (pair 3 5)
      reject 99 (both "rel m x y === True")
      reject 99 (both "rel m y x === False")
      reject 99 (relationLaw "m n x y" "rel m x y === True, rel n y x === True" "x === y")
      -- The first two premises suffice for antisymmetry, but a guarded
      -- client equation cannot introduce a second implementation.
      reject 99 (relationLaw "m n x y"
        "rel m x y === True, rel m y x === True, rel n x y === True" "x === y")
      let access = unlines ["import Recursion","interface Alternate t where",
                            "  get :: t -> Layer t t","  put :: Layer t t -> t"]
          oneWay = access ++ "  law trip z = z === put (get z)\n"
          aligned = "law aligned p x = put p (get p x) === x\nstep = snd"
      expect (oneWay ++ aligned) (pair 3 5)
      expect (oneWay ++ "law twice p x = put p (get p (put p (get p x))) === x\nstep = snd") (pair 3 5)
      reject 99 (access ++ aligned)
      reject 99 (oneWay ++ "law converse p x = get p (put p x) === x\nstep = snd")
      reject 99 (oneWay ++ "law mixed p q x = put p (get q x) === x\nstep = snd")
      let flipped result = oneWay ++ unlines
            [ "data Bit = End | Join Bit Bit","derive Layer Bit"
            , "out End = Bit.Layer.Join End End","out (Join End End) = Bit.Layer.End"
            , "out (Join l r) = Bit.Layer.Join l r","into Bit.Layer.End = Join End End"
            , "into (Bit.Layer.Join End End) = End","into (Bit.Layer.Join l r) = " ++ result
            , "implementation flipped :: Alternate Bit where","  get = out","  put = into","step = snd" ]
      expect (flipped "Join l r") (pair 3 5)
      reject 99 (flipped "Join r l")
      reject 65 (access ++ "keep :: (t -> Nat) -> Layer t a -> Layer t a\nkeep _ x = x\nbad = keep (\\_ -> 0)\nstep = snd")
      reject 65 (access ++ "bad :: Alternate Nat -> Nat\nbad _ = 1\nstep = snd")
      reject 66 (unlines ["import Recursion","data Other = Other (List T)",
                          "data T = End | Next T Other","derive Layer T","step = snd"])
      let iface = unlines ["interface Op a where","  op :: a -> a","  law unchanged x = op x === x",
                           "implementation natOp :: Op Nat where"]
      expect (iface ++ "  op x = x\nstep ((n,_),_) = (op natOp n,0)") (pair 3 0)
      reject 99 (iface ++ "  op x = x+1\nstep = snd")
      reject 69 (iface ++ "  op x = op natOp x\nstep = snd")
      reject 67 "interface Op a where\n  op :: Nat -> Nat\nstep = snd"
      reject 68 "interface Op a where\n  op :: a -> a\n  law missing x = f x === x\nstep = snd"
      reject 14 "helper = snd"
      reject 97 "step ((n,m),_) = (f n m,0); f x y requires y > 0; f x y = x/y"
      reject 90 "f n decreasing n; f n = f n; step = snd"
      expect "f n = g n; g n = f n; step = snd" (pair 3 5)
      reject 90 "f n = g n; g n = f n; step ((n,_),_) = (f n,0)"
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
      reject 90 "loop n = if n == 0 then loop (n-1) else 0; step ((n,_),_) = (loop n,0)"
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
        expected <- compileFile (dir </> name <.> "tel") >>= either fail pure
        program <- runWith (cErased compiler) (bundle name files libraryFiles) >>= checked
        forM_ samples $ \value -> do
          let x = boundary (N 2) value
          want <- either fail pure (interp (cErased expected) x)
          got <- either fail pure (interp program x)
          unless (got == want) (fail (show (value,got,want)))
    _ -> forM_ options $ \src -> do
      result <- run (bundle "Root" [("Root",src)] libraryFiles)
      either fail (putStr . ppProgram) (decodeProgram result)
