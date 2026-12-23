-- End-to-end checks for the compiler on source bundles.
module Main (main) where

import Control.Exception (bracket)
import Control.Monad (forM, forM_, unless, when)
import Backend.X86 (findCCompiler, linkObject)
import Backend.X86.ELF (ElfInput, buildElfModule, elfRelocs, elfBitmap, elfSlots, elfText)
import Backend.X86.Encode (relSymbol)
import qualified Data.ByteString as BS
import Data.List.NonEmpty (NonEmpty(..))
import Data.Char (isLower)
import Data.Either (isLeft)
import Data.List (intercalate, isInfixOf, isPrefixOf, mapAccumL, stripPrefix)
import Numeric.Natural (Natural)
import System.Directory (createDirectory, getTemporaryDirectory, removeFile)
import System.Environment (getArgs, getExecutablePath)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), (<.>))
import System.Info (arch, os)
import System.IO (hClose, hSetBuffering, BufferMode(..), openTempFile, stdout)
import System.Process (callProcess, readProcessWithExitCode)
import Core.Content (termId)
import Core.Cost (Cost(..), Model(..), measureFresh, measureAllocation, measureTotals)
import Core.Eval (evalWith, inheritedSpace)
import Core.Library (Prim(PDivmod), allPrims, primVal)
import Core.Report
import Core.Term (Term)
import Core.Text (printTerm, parseTerm)
import Core.Value
import qualified CompilerHost as Host
import CoreReply
import NativeReply (decodeNative)
import SourceBundle
import StepChecks
import TypedParity (typedParity, compareStream)
import Surface.Compile (cStep, compileFile)

type Runner = Host.Compiler
type Artifacts = (Term,Term)

tiny :: String -> Val
tiny src = bundle "Root" [("Root",src)] [("Prelude","")]

build :: Runner -> Val -> IO Artifacts
build run input = do
  reply <- run input
  unless (isZero (fstV reply)) (fail (diagnostic reply))
  either fail pure (decodeBuild reply)

reject :: Runner -> Int -> String -> IO ()
reject run tag src = do
  r <- run (tiny src)
  unless (fstV r == N 2 && map (fst . row) (fromListV (sndV r)) == [80,tag])
    (fail ("expected " ++ show tag ++ " for " ++ src ++ ", got " ++ diagnostic r))

-- This backend budgets all fresh allocations. Check both fields for
-- equality so an arbitrary overestimate cannot pass as a good prediction.
checkTotals :: (Val -> Val) -> Val -> (Natural,Natural) -> IO ()
checkTotals predict input (work,allocation) = do
  let space = inheritedSpace input + allocation
  report <- either fail pure (decodeReport Standard (predict input))
  unless (lookupBound "time" report == Just work && lookupBound "space" report == Just space)
    (fail ("expected " ++ show (work,space) ++ ", got " ++ show report))

check :: Artifacts -> [(Val,Val)] -> IO ()
check (code,clock) samples = do
  let predict = evalWith True clock
  forM_ samples $ \(input,want) -> do
    let (actual,Cost work fresh) = measureFresh Digits code input
        allocation = measureAllocation Digits code input
    unless (actual == want) (fail (show (input,want,actual)))
    unless (fresh <= allocation) (fail (show (input,fresh,allocation)))
    checkTotals predict input (work,allocation)

digitsFile :: Term -> String
digitsFile = ("-- newlang-cost 1 digits standard\n" ++) . printTerm "cost"

roundTrip :: Artifacts -> IO Artifacts
roundTrip (code,clock) = do
  parsed <- either fail pure (parseTerm (printTerm "step" code))
  price <- either fail pure (parsePredictor (digitsFile clock))
  let decoded = predictionTerm price
  unless (predictionModel price == Digits && schema price == Standard &&
          termId parsed == termId code && termId decoded == termId clock)
    (fail "artifact serialization changed its identity")
  pure (parsed,decoded)

numbers :: Integer -> Integer -> Val
numbers a b = pairV (N (fromInteger a)) (N (fromInteger b))

factorial, loop :: String
factorial = "step ((n,_),_) = (f n,0); f n decreasing n; f 0 = 1; f n = n * f (n-1)"
loop = "step (_, (s,i)) = (s,loop i); loop x = loop x"

smoke :: Runner -> Int -> IO ()
smoke run tag = do
  artifacts <- build run (tiny factorial)
  check artifacts [(boundary (N n) zeroV,pairV (N (product [1..n])) zeroV) | n <- [0..5]]
  reject run tag loop

-- A known singleton exposes the same recursive call as the direct
-- definition. Both the machine and its predictor should agree.
recursiveCallbacks :: Runner -> IO ()
recursiveCallbacks run = do
  let helper = "each f z [] = z; each f z (x:xs) = each f (f z x) xs"
      walk body = unlines ["walk [] n = n+1", "walk (y:ys) n = " ++ body,
                           "step (_, (s,PackFix xs)) = (s,walk xs 0)"]
      via body = helper ++ "\n" ++ walk body
      call = "each (\\r _ -> walk ys r) n "
      signature = "each :: (Nat -> Nat -> Nat) -> Nat -> List Nat -> Nat\n"
      compile = build run . tiny
      ids (code,clock) = (termId code,termId clock)
      outputs body answers = do
        result <- compile (via body)
        check result [(boundary (N 3) (N n),pairV (N 3) (N a)) | (n,a) <- zip [0..] answers]
  direct <- compile (walk "walk ys n")
  forM_ [ via (call ++ "[y]")
        , walk ("let " ++ helper ++ " in " ++ call ++ "[0]")
        , signature ++ via (call ++ "[0]")
        , via (call ++ "(if n == 0 then [0] else [0])")
        , via (call ++ "(snd (n,[0]))")
        , via ("case (n,[0]) of (_,as) -> " ++ call ++ "as")
        ] $ \src -> do
    actual <- compile src
    unless (ids direct == ids actual) (fail ("unexpected callback artifacts for " ++ src))
  outputs (call ++ "[0,0]") [1,2,4,8,16]
  -- A captured pair is available inside either arm. A joined pair
  -- must read the selected head, even when both arms have length one.
  outputs ("let xs = [0] in if n == 0 then each (\\r _ -> walk ys (r+1)) n xs " ++
           "else each (\\r _ -> walk ys (r+2)) n xs") [1,2,4,6,8]
  outputs "each (\\r a -> walk ys (r+a)) n (if n == 0 then [n+2] else [n+5])" [1,3,10,24,52]
  -- The empty case skips the callback, but arguments are strict.
  outputs "each (\\r _ -> walk (y:ys) r) n []" [1,0,0,0,0]
  reject run 96 (via (call ++ "[assert (\\_ -> False) 0]"))
  reject run 96 (via (call ++ "(if n == 0 then [0] else [assert (\\_ -> False) 0])"))
  reject run 90 (via "each (\\r _ -> walk (y:ys) r) n [0]")
  -- The callback consumes one outer cell. At a fixed level, each
  -- consumes the dynamic tail while the callback's capture stays put.
  outputs "each (\\r _ -> walk ys (r+1)) n ys" [1,0,1,4,15,64]
  let repeatN = "repeatN 0 f x = x; repeatN k f x = repeatN (k-1) f (f x)"
      nested = unlines
        [ repeatN, "walk 0 m x = x+1"
        , "walk k m x = repeatN m (walk (k-1) m) x"
        , "step ((n,m),_) = (walk n m 0,0)" ]
  -- Both inputs are runtime values. Include a count above the
  -- specializer's unfolding limit and a reset to the full count.
  powers <- compile nested
  check powers [(boundary (N n) (N m),pairV (N (m^n)) zeroV)
               | (n,m) <- [(0,0),(2,0),(3,2),(2,9),(9,1)]]
  -- A left child can have an arbitrarily long spine. With a chain
  -- down the left, all nonempty inputs here have spine length one.
  trees <- compile (unlines
    [ repeatN, "walk (PackFix []) m x = x+1"
    , "walk (PackFix (child:_)) m x = repeatN m (walk child m) x"
    , "step ((m,_),(_,t)) = (walk t m 0,0)" ])
  let chain = iterate (\x -> pairV x zeroV) zeroV
  check trees [(boundary (N 2) t,pairV (N answer) zeroV)
              | (t,answer) <- zip chain [1,2,4,8,16]]
  -- One tail call per tick makes an undercount visible at the final
  -- reset. Either the initial count or the reset value can be larger.
  grid <- compile (unlines
    [ "grid 0 0 m x = x"
    , "grid n 0 m x = grid (n-1) m m (x+1)"
    , "grid n j m x = grid n (j-1) m (x+1)"
    , "step ((n,m),_) = (grid n n m 0,0)" ])
  check grid [(boundary (N n) (N m),pairV (N (n*(m+2))) zeroV)
             | (n,m) <- [(0,0),(0,7),(8,0),(3,5),(5,11)]]
  -- A result can grow across levels. It cannot set the inner budget.
  reject run 90 (unlines
    [ repeatN, "walk 0 x = x+1", "walk k x = repeatN x (walk (k-1)) x"
    , "step ((n,m),_) = (walk n m,0)" ])
  reject run 90 ("walk k m x decreasing m\n" ++ nested)
  reject run 96 (via "each (\\r _ -> walk ys (assert (\\_ -> False) r)) n ys")
  reject run 90 (via "each (\\r _ -> walk (y:ys) r) n ys")
  reject run 90 (via (call ++ "(if n == 0 then [0] else [0,0])"))
  -- A successful use at [] cannot discharge the independent signature.
  reject run 90 (signature ++ "each f z [] = z; each f z (x:xs) = each f (f z x) (x:xs)\n" ++
                 walk (call ++ "[]"))

-- Tracing all live cells after each allocation is prohibitively slow
-- for the compiler itself. The reference machine records both totals
-- even when that traversal is disabled.
compilerCost :: Artifacts -> IO ()
compilerCost (code,clock) = do
  let predict = evalWith True clock
  forM_ [("malformed",zeroV),("rejection",tiny loop),("factorial",tiny factorial)] $ \(label,src) -> do
    let input = boundary zeroV src
        totals = measureTotals Digits code input
    checkTotals predict input totals
    putStrLn (label ++ " measured and predicted (time, allocation) " ++ show totals)

-- Exercise the accounting blocks directly. Source arithmetic normally
-- receives numerals, but every intrinsic is defined on arbitrary trees.
-- Both early stop and fuel exhaustion must charge the final split.
machineCosts :: IO ()
machineCosts = do
  client <- loadClient "self-host/Assemble.tel"
    [ "import Assemble", "import Core", "import MachineCode"
    , "step _ ="
    , "  let ops = map Use (indices 6)"
    , "      extra = [Test First Second First,Repeat (go Pass),Repeat (stop Pass)]"
    , "      root = Seq Second (fields (append ops extra))"
    , "  in case assemble (Object [] root) of"
    , "    Nothing -> (0,(4,[]))"
    , "    Just ((code,clock),t) -> (0,(0,(1,1,9,[code,clock]):map row (tableRows t)))" ]
  reply <- runBoth client "machine accounting" zeroV
  artifacts <- either fail pure (decodeBuild reply)
  let values = [zeroV,N 1,N 2,N 7,N 8,N 9, numbers 2 7,
                listV [zeroV,N 1,N 3],pairV zeroV (numbers 1 8)]
      answer a b = listV ([primVal p (pairV a b) | p <- allPrims] ++
                          [if isZero a then a else b,b,b])
  check artifacts [(boundary a b,answer a b) | a <- values,b <- values]

  -- Shared prefixes must charge every projection on every read.
  slots <- loadClient "self-host/Assemble.tel"
    [ "import Assemble", "import Core", "import MachineCode"
    , "step _ ="
    , "  let root = Seq (Seq Second Second) (fields [pick 64,pick 63,pick 64,pick 0])"
    , "  in case assemble (Object [] root) of"
    , "    Nothing -> (0,(4,[]))"
    , "    Just ((code,clock),t) -> (0,(0,(1,1,9,[code,clock]):map row (tableRows t)))" ]
  paths <- runBoth slots "shared projections" zeroV >>= either fail pure . decodeBuild
  check paths [(boundary zeroV (listV (map N [1..65])),listV (map N [65,64,65,1]))]

temporaryFile :: (FilePath -> IO a) -> IO a
temporaryFile use = do
  tmp <- getTemporaryDirectory
  let reserve = do
        (path,h) <- openTempFile tmp "telomare-build-test"
        hClose h
        pure path
  bracket reserve removeFile use

linked :: ElfInput -> [ElfInput] -> (([String] -> String -> IO (ExitCode,String,String)) -> IO ()) -> IO ()
linked entry bodies test = when (arch == "x86_64" && os == "linux") $
  temporaryFile $ \path -> do
    linkObject path (buildElfModule entry bodies) >>= either fail pure
    test (readProcessWithExitCode path)

nativeChecks :: Runner -> IO ()
nativeChecks run = do
  let source = unlines
        [ "count n decreasing n"
        , "count n = if n < 1 then 0 else 1 + count (n - 1)"
        , "step ((_,n),_) = (0,(count n,count (n+1)))" ]
      request src = nativeBundle "Root" [("Root",src)] [("Prelude","")]
      decode = decodeNative "nl_main"
      bad bytes links = listV [zeroV, listV (map N [0,0,10,1,1]),
        listV (map N ([0,0,11,1] ++ bytes)), listV (map N ([0,0,12] ++ links))]
      call = [256^ (5 :: Int) + 232]
      mapped site mask = listV [zeroV, listV (map N [0,0,10,2,1]),
        listV (map N ([0,0,11,9,256+190,256^(4::Int)+site] ++ call)),
        listV (map N [0,0,12,6,1]),listV (map N [0,0,13,mask])]
  unless (all (isLeft . decode)
    [zeroV, bad [512] [], bad [256+195] [1,0], bad call [1,6],
     bad call [1,0,1,0], bad (256:call) [1,0], mapped 1 0, mapped 0 512])
    (fail "accepted malformed native code")
  table :| _ <- either fail pure (decode (mapped 0 258))
  unless (elfBitmap table == [2,1]) (fail "wrong slot order in native root map")
  rejected <- run (request loop)
  unless (fstV rejected == N 2) (fail "native build bypassed verification")
  reply <- run (request source)
  entry :| bodies <- either fail pure (decode reply)
  when (null bodies) (fail "missing shared native functions")
  linked entry bodies $ \execute -> do
    result <- execute ["--cells","128"] "0\n5\n9\n"
    unless (result == (ExitSuccess,"2\n(5, 6)\n(9, 10)\n",""))
      (fail ("native calls under collection: " ++ show result))
    (status,out,err) <- execute ["--instructions","45"] "50\n0\n"
    unless (status /= ExitSuccess && "InstructionLimit" `isInfixOf` err && out == "2\n")
      (fail ("native refusal and recovery: " ++ show (status,out,err)))
  -- Both numeric and structural ranks are proof-only in native code.
  unless ("nl_x86_nodes" `notElem` concatMap (map relSymbol . elfRelocs) (entry:bodies))
    (fail "counted nodes for a numerical rank")
  equality <- run (request "step (_, (s,i)) = (i,same i s)")
  eq :| helpers <- either fail pure (decode equality)
  unless ("nl_x86_nodes" `notElem` concatMap (map relSymbol . elfRelocs) (eq:helpers))
    (fail "structural recursion still evaluates its rank")
  linked eq helpers $ \execute -> do
    let tree = "(((1,2),1),0)\n"
    result <- execute ["--cells","128"] (tree ++ tree ++ "0\n0\n")
    unless (result == (ExitSuccess,"0\n1\n0\n1\n",""))
      (fail ("native tree equality: " ++ show result))
  numeral <- run (request "step (_, (_,i)) = (0,withNat 0 (\\_ -> 1) i)")
  tag :| moreTags <- either fail pure (decode numeral)
  unless (null moreTags) (fail "withNat emitted a traversal")
  linked tag moreTags $ \execute -> do
    result <- execute ["--instructions","10"]
      "0\n3\n18446744073709551616\n(0,3)\n(0,(1,0))\n(1,2)\n"
    unless (result == (ExitSuccess,"1\n1\n1\n1\n0\n0\n",""))
      (fail ("native numeral tags: " ++ show result))
  mutual <- run (request (unlines
    [ "f 0 = 1", "f n = g (n-1)", "g 0 = 0", "g n = f (n-1)"
    , "step ((_,n),_) = (0,(f n,g n))" ]))
  parity :| group <- either fail pure (decode mutual)
  -- Two entry points and one shared component.
  unless (length group == 3) (fail ("unexpected mutual function count: " ++ show (length group)))
  linked parity group $ \execute -> do
    let evenAnswer = numbers 1 0
        oddAnswer = numbers 0 1
    result <- execute ["--cells","64"] "0\n5\n60\n"
    unless (result == (ExitSuccess,unlines (map showVal [evenAnswer,oddAnswer,evenAnswer]),""))
      (fail ("native mutual recursion: " ++ show result))
  -- A huge rank and two overlapping children used to require constructing
  -- exponential fuel even on the immediate return path. The instruction
  -- budget must still stop an expensive path and preserve the prior state.
  early <- run (request (unlines
    [ "f n decreasing n"
    , "f n = if n > 100 then 7 else if n < 2 then 1 else f (n-1) + f (n-2)"
    , "step ((s,n),_) = (s+1,s + f n)" ]))
  fast :| calls <- either fail pure (decode early)
  linked fast calls $ \execute -> do
    (status,out,err) <- execute ["--cells","256","--instructions","40"]
      "18446744073709551616\n10\n0\n"
    unless (status /= ExitSuccess && "InstructionLimit" `isInfixOf` err && out == "7\n2\n")
      (fail ("native early return and rollback: " ++ show (status,out,err)))
  let nested = unlines
        [ "grid 0 0 m x = x"
        , "grid n 0 m x = grid (n-1) m m (x+1)"
        , "grid n j m x = grid n (j-1) m (x+1)"
        , "step ((n,m),(s,_)) = (s,grid n n m 0)" ]
  grid :| gridBodies <- run (request nested) >>= either fail pure . decode
  linked grid gridBodies $ \execute -> do
    result <- execute ["--state","3","--cells","128"] "0\n5\n11\n"
    unless (result == (ExitSuccess,"6\n21\n39\n",""))
      (fail ("native nested descent: " ++ show result))
  -- The reset and countdown are valid. The extra path that keeps
  -- both ranks unchanged must survive the retry with nested orders.
  reject run 90 (unlines
    [ "grid 0 0 m = 0"
    , "grid n 0 m = grid (n-1) m m"
    , "grid n j m = if j == 1 then grid n j m else grid n (j-1) m"
    , "step ((n,m),_) = (0,grid n n m)" ])
  -- One arm projects from a known pair. Its sibling still needs the
  -- whole pair, so the backward pass must keep the original definition.
  let escape = "step ((s,n),_) = let p = (s,n) in if n > 2 then (s,p) else (s,(snd p,fst p))"
  pair :| pairBodies <- run (request escape) >>= either fail pure . decode
  linked pair pairBodies $ \execute -> do
    result <- execute ["--state","9"] "1\n3\n4\n2\n"
    unless (result == (ExitSuccess,"(1, 9)\n(9, 3)\n(9, 4)\n(2, 9)\n",""))
      (fail ("escaping pair across branches: " ++ show result))
  -- At the second call only the head of the first list remains live.
  -- Keeping the caller's whole frame rooted requires 131 cells here.
  let lists = ["make 0 xs = xs","make n xs = make (n-1) (n:xs)",
               "peek [] = 0","peek (x:_) = x"]
      release = unlines (lists ++
        ["step ((s,n),_) =", "  let x = make n []", "      a = peek x",
         "      y = make (n+1) []", "  in (s,(a,peek y))"])
  first :| maker <- run (request release) >>= either fail pure . decode
  linked first maker $ \execute -> do
    result <- execute ["--cells","65"] "64\n"
    unless (result == (ExitSuccess,"(1, 1)\n","")) (fail ("dead caller roots: " ++ show result))
  -- The first list must survive the second call. Only the first arm
  -- needs it after the predicate. The other arm can build a third list.
  let arms = unlines
        [ "make 0 x xs = xs", "make n x xs = make (n-1) x (x:xs)"
        , "peek [] = 0", "peek (x:_) = x", "step ((s,n),_) ="
        , "  let xs = make n 7 []", "      ys = make (n+1) 8 []"
        , "      answer = if n < 50 then (peek ys,peek xs) else (peek ys,peek (make n 9 []))"
        , "  in (s,answer)" ]
  branch :| builders <- run (request arms) >>= either fail pure . decode
  linked branch builders $ \execute -> do
    result <- execute ["--cells","132"] "45\n64\n45\n"
    unless (result == (ExitSuccess,"(8, 7)\n(8, 9)\n(8, 7)\n",""))
      (fail ("branch-specific roots: " ++ show result))
  -- A long chain of single-use locals needs a single home above the
  -- four boundary slots, plus one scratch slot for helper results.
  let chain = unlines (["step ((s,n),_) =", "  let x0 = n+1"] ++
        ["      x" ++ show i ++ " = x" ++ show (i-1) ++ " * 2" | i <- [1..16::Int]] ++
        ["  in (s,x16)"])
  linear :| extra <- run (request chain) >>= either fail pure . decode
  unless (elfSlots linear <= 6) (fail ("unreused locals: " ++ show (elfSlots linear)))
  linked linear extra $ \execute -> do
    result <- execute [] "2\n"
    unless (result == (ExitSuccess,"196608\n","")) (fail ("slot reuse: " ++ show result))
  -- The total forces all 72 values before the smaller sums can
  -- release their operands. The wide input forces collection with
  -- gaps on both sides of slot 64 and sums in reused slots.
  let indices = [0..71] :: [Natural]
      kept = filter (`notElem` [2,4,5,66,68,69]) indices
      name i = "x" ++ show i
      gaps = unlines (["step ((s,n),_) ="] ++
        [indent ++ name i ++ " = n+" ++ show (i+1)
        | (i,indent) <- zip indices ("  let ":repeat "      ")] ++
        ["      total = " ++ intercalate "+" (map name indices),
         "      a = x5+x66", "      b = x4+x69", "      c = x2+x68",
         "  in (s,[total,a,b,c," ++ intercalate "," (map name kept) ++ "])"])
      answers n = let value i = n+i+1
                      sums = [sum (map value indices),2*n+73,2*n+75,2*n+72]
                  in showVal (listV (map N (sums ++ map value kept)))
  wideFrame :| helpersWide <- run (request gaps) >>= either fail pure . decode
  unless (elfSlots wideFrame <= 81) (fail ("wide slot reuse: " ++ show (elfSlots wideFrame)))
  linked wideFrame helpersWide $ \execute -> do
    let inputs = [0,2^(64::Int),0]
    result <- execute ["--cells","212"] (unlines (map show inputs))
    unless (result == (ExitSuccess,unlines (map answers inputs),""))
      (fail ("wide frame roots: " ++ show result))
  forecastChecks run
  parallelChecks run
  -- Two references must share one definition. Dead definitions need no
  -- code. Exercise zero fuel, exhaustion, wide fuel and an early return.
  client <- loadClient "self-host/X86.tel"
    [ "import MachineCode", "import X86"
    , "step _ ="
    , "  let body = Repeat (Test Pass (stop Pass) (go unit))"
    , "      root = Fan nil (Seq (Skip 2) (Fan (Use 90) (Use 90)))"
    , "  in (0,native (Object [(80,BadCode),(90,body)] root))" ]
  shared :| functions <- runBoth client "native loop" zeroV >>= either fail pure . decode
  unless (length functions == 1) (fail "expected one shared loop")
  linked shared functions $ \execute -> do
    result <- execute [] "0\n(1,0)\n(1180591620717411303424,0)\n(3,8)\n"
    unless (result == (ExitSuccess,"1\n(1, 1)\n(1, 1)\n(8, 8)\n",""))
      (fail ("native loop: " ++ show result))
  let emit label body = do
        program <- loadClient "self-host/X86.tel"
          (["import MachineCode", "import X86", "step _ ="] ++ body)
        runBoth program label zeroV >>= either fail pure . decode
  -- List matches must test the value directly. Scanning the spine of
  -- each successive tail makes a linear traversal quadratic. Exercise
  -- a saved operand, a computed operand and both encodings of zero.
  tests :| testBodies <- emit "native zero comparisons"
    [ "  let input = sn Second"
    , "      eq a b = Seq (Fan a b) (Use 4)"
    , "      positive = Seq (Fan nil (ReadSlot 0)) (Use 3)"
    , "      answers = fields [eq (ReadSlot 0) nil,eq (literal 0) input,positive]"
    , "  in (0,native (Object [] (LetSlot input (Fan nil answers))))" ]
  when ("nl_x86_prim2" `elem` concatMap (map relSymbol . elfRelocs) (tests:testBodies))
    (fail "zero comparison emitted a general arithmetic call")
  linked tests testBodies $ \execute -> do
    let inputs = [zeroV,N 256,N (2^(64::Int)),pairV zeroV (pairV (N 1) zeroV),listV [N 3,N 4]]
        answer v = if isZero v then listV [N 1,N 1,zeroV] else listV [zeroV,zeroV,N 1]
    result <- execute [] (unlines (map showVal inputs))
    unless (result == (ExitSuccess,unlines (map (showVal . answer) inputs),""))
      (fail ("native zero comparisons: " ++ show result))
  -- Both arguments are computed. A tagged operand on either side must
  -- preserve the general tree semantics, including monus returning a tail.
  trees :| treeBodies <- emit "native tree arithmetic"
    [ "  let op i = Seq (Fan First Second) (Use i)"
    , "      root = Seq (sn Second) (Fan nil (fields (map op (indices 5))))"
    , "  in (0,native (Object [] root))" ]
  linked trees treeBodies $ \execute -> do
    let values = [zeroV,N 1,N 3,listV [N 7,N 8,N 9],pairV zeroV (numbers 1 8)]
        inputs = [pairV x y | x <- values, y <- values]
        answer v = listV [primVal p v | p <- take 5 allPrims]
    result <- execute [] (unlines (map showVal inputs))
    unless (result == (ExitSuccess,unlines (map (showVal . answer) inputs),""))
      (fail ("native tree arithmetic: " ++ show result))
  -- Raw division is total even though source divisors must be positive.
  -- A remainder can retain the actual subtree, including its left fields.
  parts :| partBodies <- emit "native division"
    [ "  let part side = DivPart side First Second"
    , "      both = Seq (Fan First Second) (Use 5)"
    , "      results = fields [part False,part True,both]"
    , "  in (0,native (Object [] (Seq (sn Second) (Fan nil results))))" ]
  linked parts partBodies $ \execute -> do
    let values = [zeroV,N 1,N 2,N 7,listV [N 7,N 8,N 9],N (2^(63::Int)),N (2^(129::Int)+1)]
        inputs = [pairV x y | x <- values, y <- values]
        answer v = let p = primVal PDivmod v in listV [fstV p,sndV p,p]
    result <- execute [] (unlines (map showVal inputs))
    unless (result == (ExitSuccess,unlines (map (showVal . answer) inputs),""))
      (fail ("native division: " ++ show result))
  -- Seventy shared levels need a wide count. Both reads must count
  -- each occurrence, including after collection and reuse of cells.
  counted :| defs <- emit "native node count"
    [ "  let grow = Seq (Fan (literal 70) (Skip 2)) (Repeat (go (Fan Pass Pass)))"
    , "      root = Fan nil (Seq grow (Fan CountNodes CountNodes))"
    , "  in (0,native (Object [] root))" ]
  linked counted defs $ \execute -> do
    let answer k = let n = N ((k+1)*2^(70::Int)-1) in showVal (pairV n n)
    result <- execute ["--cells","150"] "0\n3\n0\n"
    unless (result == (ExitSuccess,unlines (map answer [0,3,0]),""))
      (fail ("native shared size: " ++ show result))
    (status,out,err) <- execute ["--cells","150"] "18446744073709551616\n0\n"
    unless (status /= ExitSuccess && "Exhausted" `isInfixOf` err && out == answer 0 ++ "\n")
      (fail ("native node count rollback: " ++ show (status,out,err)))
  -- The result pair is the only cons. Neither the two bindings nor
  -- the argument to addition should need an arena cell.
  local :| rest <- emit "native locals"
    [ "  let add = plus (ReadSlot 1) (ReadSlot 0)"
    , "      code = LetSlot (Skip 2) (LetSlot (literal 2) (Fan nil add))"
    , "  in (0,native (Object [] code))" ]
  let symbols = map relSymbol (elfRelocs local)
  unless (length (filter (== "nl_x86_cons") symbols) == 1 &&
          "nl_x86_prim2" `elem` symbols) (fail "materialized a local or primitive operand pair")
  linked local rest $ \execute -> do
    result <- execute [] "0\n5\n18446744073709551616\n"
    unless (result == (ExitSuccess,"2\n7\n18446744073709551618\n",""))
      (fail ("native local arithmetic: " ++ show result))
    (status,out,err) <- execute ["--instructions","2"] "5\n"
    unless (status /= ExitSuccess && "InstructionLimit" `isInfixOf` err && null out)
      (fail ("missing projection charge: " ++ show (status,out,err)))
  tooFar <- loadClient "self-host/X86.tel"
    [ "import MachineCode", "import X86"
    , "step _ = (0,native (Object [] (Skip 2147483648)))" ]
  refused <- runBoth tooFar "unencodable projection charge" zeroV
  unless (refused == pairV (N 4) zeroV) (fail "accepted a negative projection charge")
  -- Only a saved environment needs to rebuild the list of locals.
  -- Test reads spanning the frame and the underlying input, including
  -- a temporary between bindings, plus reconstruction in both branches.
  saved :| more <- emit "escaping native locals"
    [ "  let inside = fields [ReadSlot 0,ReadSlot 1,ReadSlot 3,First,Second,Pass]"
    , "      branch = LetSlot (literal 18446744073709551617) inside"
    , "      code = LetSlot (ReadSlot 0) (Fan nil (Test Second branch First))"
    , "  in (0,native (Object [] (Seq (Skip 2) code)))" ]
  linked saved more $ \execute -> do
    let big = N (2^(64::Int)+1)
        env = listV [N 7,N 7,N 8]
        full = pairV big env
        expected = listV [big,N 7,N 8,full,N 3,pairV full (N 3)]
    result <- execute [] "([7,8],3)\n([7,8],0)\n"
    unless (result == (ExitSuccess,unlines (map showVal [expected,env]),""))
      (fail ("native environment: " ++ show result))

-- The two expansions of mix see a predicate and a free argument
-- beneath a chain of local bindings. The outer branches differ.
sharingProgram :: String -> String -> [String]
sharingProgram other fallback =
  let mix name lastTerm = name ++ " n s = if n > 4 then n" ++
        concat (replicate 23 "+1") ++ lastTerm ++ " else " ++ fallback
  in [mix "mix" "+1",mix "other" other,
      "step ((s,n),_) = if n < 8 then (s,mix n s) else (s,other n s + 100)"]

-- The forecast visits the serial path. Check the trace independently
-- against a linked step with different schedules and refusal thresholds.
parallelChecks :: Runner -> IO ()
parallelChecks run = do
  let compile make source = run (make "Root" [("Root",source)] [("Prelude","")])
        >>= either fail pure . decodeNative "nl_main"
      profile = profileWithin "100000000"
      profileWithin = profileAt "7"
      profileAt seed limit program inputs expected = do
        root :| defs <- compile spanBundle program
        linked root defs $ \execute -> do
          result <- execute ["--state",seed,"--jobs","4","--cells","2000000",
                             "--instructions",limit] inputs
          unless (result == (ExitSuccess,expected,"")) (fail ("span: " ++ show result))
      binary leaf body result = unlines
        [ "f n decreasing n", "f n = if n < 2 then " ++ leaf ++ " else " ++ body
        , "step ((s,n),_) = " ++ result ]
      fib = unlines ["fib n decreasing n",
        "fib n = if n < 2 then n else fib (n-1) + fib (n-2)",
        "step ((s,n),_) = (s+1,(s,fib n))"]
      independent = unlines ["f 0 x = x","f n x = f (n-1) (x+1)",
        "step ((s,n),_) = (s+1,(f n s + 3,f (n+1) (s*2)))"]
      batches = unlines ["f 0 x = x","f n x = f (n-1) (x+1)",
        "g 0 x = x","g k x = g (k-1) (f 1000 x + f 1001 x)",
        "step ((s,n),_) = (s+1,g n (18446744073709551616+s))"]
      dependent = unlines ["f 0 = 1","f n = f (n-1)",
        "step ((s,n),_) = (s+1,f (f n + 1))"]
      mapping next = unlines
        [ "f 0 a = a", "f n a = f (n-1) (a+1)"
        , "work k [] = []"
        , "work k (x:xs) = (if x < 2 then x else f x k) : work " ++ next ++ " xs"
        , "build 0 = []", "build n = n:build (n-1)"
        , "step ((s,n),_) = (s+1,work s (build n))" ]
  profile (unlines (sharingProgram "+1" "n")) "1\n5\n11\n"
    (unlines (replicate 3 "(2, 2, 0, 0, 3, 6, 3)"))
  profile (mapping "k") "0\n3\n4\n8\n9\n" (unlines
    ["(6, 6, 0, 0, 2, 5, 2)", "(30, 30, 0, 0, 29, 32, 29)",
     "(38, 26, 3, 3, 546, 41, 38)", "(89, 50, 6, 3, 582, 77, 74)",
     "(105, 66, 6, 3, 591, 86, 83)"])
  ordered :| kernels <- compile nativeBundle (mapping "k")
  linked ordered kernels $ \execute -> do
    let inputs = "0\n3\n4\n8\n9\n"
        answers = unlines ["0","[11, 10, 1]","[13, 12, 11, 1]",
          "[18, 17, 16, 15, 14, 13, 12, 1]","[20, 19, 18, 17, 16, 15, 14, 13, 1]"]
    forM_ ["1","2","4"] $ \jobs -> do
      let attempt limit = execute ["--state","7","--jobs",jobs,"--instructions",limit]
      result <- attempt "105" inputs
      unless (result == (ExitSuccess,answers,"")) (fail ("ordered map: " ++ show result))
      (status,out,err) <- attempt "104" "9\n3\n"
      unless (status /= ExitSuccess && out == "[10, 9, 1]\n" && "InstructionLimit" `isInfixOf` err)
        (fail ("map rollback: " ++ show (status,out,err)))
    (status,out,err) <- execute ["--state","7","--jobs","4","--parallel-stats"] "4\n"
    unless (status == ExitSuccess && out == "[11, 10, 9, 1]\n" && "batch_offers=3" `elem` words err)
      (fail ("missing map offers: " ++ show (status,out,err)))
  -- An evolving argument disqualifies the loop even if the calls
  -- within an iteration can still be scheduled as an independent pair.
  carry :| more <- compile nativeBundle (mapping "(k+1)")
  linked carry more $ \execute -> do
    (status,out,err) <- execute ["--state","7","--jobs","4","--parallel-stats"] "4\n"
    unless (status == ExitSuccess && out == "[11, 11, 11, 1]\n" && "batch_offers=0" `elem` words err)
      (fail ("loop-carried argument: " ++ show (status,out,err)))
  -- Short pairs and several collections must leave the later map eligible.
  -- Check offers, since an actual steal depends on worker wakeup time.
  prefix :| rest <- compile nativeBundle (unlines
    [ "f 0 x = x", "f n x = f (n-1) (x+1)"
    , "g 0 x = x", "g k x = g (k-1) (f 80 x + f 81 x)"
    , "work k [] = []", "work k (x:xs) = f k x : work k xs"
    , "step ((s,n),_) ="
    , "  let a = g 100 (18446744073709551616+s)"
    , "  in (s+1,if a < 1 then [] else work n [1,2,3,4])" ])
  linked prefix rest $ \execute -> do
    (status,out,err) <- execute ["--state","7","--jobs","4","--cells","13000",
                                "--parallel-stats"] "50000\n"
    unless (status == ExitSuccess && out == "[50001, 50002, 50003, 50004]\n" &&
            "batch_offers=3" `elem` words err && "collections=0" `notElem` words err)
      (fail ("scheduling after cheap calls: " ++ show (status,out,err)))
  profile dependent "8\n" "(15, 15, 0, 0, 3, 6, 3)\n"
  profile independent "0\n8\n" "(6, 4, 1, 1, 260, 9, 6)\n(22, 12, 1, 1, 260, 9, 6)\n"
  -- The resumed sum becomes the next record's countdown. Taking the
  -- left child instead reaches zero in one visit on a numeric input.
  let savedCount child = unlines
        [ "go (PackFix []) = 7", "go (PackFix (x:xs)) = go " ++ child ++ " + 5"
        , "spin 0 x = x", "spin n x = spin (n-1) (x+1)"
        , "step ((s,_),(_,i)) = (go i,spin s 0)" ]
      spines = "1000000000000\n[7]\n0\n"
  profileWithin "350" (savedCount "(PackFix xs)") spines
    (unlines ["(2000000000012, 2000000000003, 1, 1, 257, 6, 3)",
              "(5000000000014, 5000000000010, 1, 1, 257, 7, 3)",
              "(17, 15, 1, 1, 256, 5, 2)"])
  profile (savedCount "x") spines
    (unlines ["(14, 10, 1, 1, 257, 6, 3)", "(21, 15, 1, 1, 257, 7, 3)", "(22, 20, 1, 1, 256, 5, 2)"])
  -- Either parameter can count down. The first sum fits below
  -- 2^128 and the second crosses it. A wide countdown also allocates
  -- for every decrement whose result is at least 2^63.
  let stride result = unlines
        [ "go x 0 = x", "go x n = go (5+x) (n-1)", "step ((s,n),_) = " ++ result ]
  profileAt "340282366920938463463374607431768211448" "160" (stride "(s,go s n)") "0\n1\n2\n20\n"
    (unlines ["(3, 3, 0, 0, 2, 9, 2)", "(4, 4, 0, 0, 5, 12, 5)",
              "(5, 5, 0, 0, 8, 15, 8)", "(23, 23, 0, 0, 62, 69, 62)"])
  profileWithin "160" (stride "(s,go s n)") "9223372036854775810\n"
    "(9223372036854775813, 9223372036854775813, 0, 0, 12912720851596686144, 12912720851596686149, 12912720851596686144)\n"
  profileAt "1000000000000" "160" (stride "let r = go n s in (r,r)") "5\n0\n"
    "(1000000000003, 1000000000003, 0, 0, 3, 6, 3)\n(5000000000008, 5000000000008, 0, 0, 3, 6, 3)\n"
  -- Adding to the counter instead of the accumulator leaves state 2.
  profile (unlines ["go 0 x = x","go n x = go (n-1) (n+1)",
                    "step ((s,n),_) = let r = go s n in (r,r)"]) "2\n0\n"
    "(10, 10, 0, 0, 3, 6, 3)\n(5, 5, 0, 0, 2, 5, 2)\n"
  profile fib "0\n1\n8\n"
    "(3, 3, 0, 0, 2, 5, 2)\n(3, 3, 0, 0, 3, 6, 3)\n(135, 17, 33, 7, 643, 138, 135)\n"
  -- Reversing the two calls changes which root frame compresses.
  -- The first result becomes the next record's state and hence its rank.
  profileWithin "500" (binary "n" "f (n-2) + f (n-1)" "(f n,f s)") "2\n3\n5\n0\n"
    (unlines ["(89, 15, 22, 7, 593, 88, 85)", "(13, 7, 3, 3, 519, 14, 11)",
              "(37, 11, 9, 5, 541, 36, 33)", "(33, 11, 8, 5, 537, 32, 29)"])
  -- Both children skip two ranks. At rank two three links compress.
  profileWithin "500" (binary "0" "f (n-2) + f (n-2)" "(s,f n)") "2\n3\n8\n"
    (unlines ["(7, 5, 1, 1, 257, 6, 3)", "(7, 5, 1, 1, 259, 8, 5)",
              "(63, 11, 15, 4, 569, 64, 61)"])
  -- Rank 64 produces a one-limb sum. Rank 65 pays twice for that
  -- subtree and once for a two-limb sum.
  profileWithin "500" (binary "n" "f (n-1) + f (n-1)" "(s,f n)") "64\n65\n"
    (unlines
      [ "(36893488147419103231, 129, 9223372036854775807, 63, 36893488147419103739, 36893488147419103234, 36893488147419103231)"
      , "(73786976294838206463, 131, 18446744073709551615, 64, 73786976294838206974, 73786976294838206469, 73786976294838206466)" ])
  -- Identical visit counts, different saved results. Use the full trace.
  profile (binary "n" "f (n-2) * f (n-1)" "(s,f n)") "8\n"
    "(135, 17, 33, 7, 641, 136, 133)\n"
  -- The two associations have the same increment and schedule. Only
  -- the first has two additions whose widths depend on the accumulator.
  let loopWith update result = unlines
        [ "f n decreasing n", "f n = if n < 2 then n else f (n-1) + f (n-2)"
        , "go 0 x = x", "go k x = go (k-1) (" ++ update ++ ")"
        , "step ((s,n),_) = " ++ result ]
      chain = "x + f 3 + f 4"
      stable = "(s,go n s)"
      trips = 4000000000000000000 :: Integer
      -- Count the results at or above each limb threshold directly.
      -- In round i, the variable sums are 7 + 5*i + offset.
      expectedLoop offsets =
        let limbs = sum [trips - (2^bits - 7 - offset + 4) `div` 5
                        | bits <- [63,64 :: Int], offset <- offsets]
            cells = 3 + 26*trips + limbs
        in "(" ++ intercalate ", " (map show
             [3+29*trips,3+9*trips,7*trips,4,cells+508,cells+3,cells]) ++ ")\n"
  forM_ [(chain,[2,5]),("x + (f 3 + f 4)",[5])] $ \(update,offsets) ->
    profileWithin "1500" (loopWith update stable) (show trips ++ "\n") (expectedLoop offsets)
  -- The second iteration crosses the immediate boundary between its
  -- two additions. A constant charge per trip misses that split.
  profileAt "9223372036854775800" "1000" (loopWith chain stable) "2\n3\n"
    "(61, 21, 14, 4, 564, 59, 56)\n(90, 30, 21, 4, 592, 87, 84)\n"
  profileAt "18446744073709551608" "1000" (loopWith "x + f 0 + f 0" stable) "10\n"
    "(53, 33, 10, 1, 531, 28, 23)\n"
  -- A surrounding fork uses the loop result as the next record's
  -- state. Duplicating x invalidates the additive shortcut.
  let stream = "(go n s,f (s % 7))"
  profileWithin "1000" (loopWith chain stream) "2\n0\n"
    "(63, 21, 15, 5, 563, 58, 55)\n(13, 7, 3, 3, 520, 15, 12)\n"
  profile (loopWith "x + x + f 4" stream) "2\n0\n"
    "(43, 21, 9, 4, 545, 40, 37)\n(9, 5, 2, 2, 388, 10, 7)\n"
  -- Same node count and height can hide different compression. Check
  -- both visit orders, including the single-node case and a numeric
  -- subtree entered with an ordinary continuation already pending.
  let countTree expr = unlines
        [ "walk (PackFix []) = 0", "walk (PackFix (x:xs)) = " ++ expr
        , "step (_, (s,i)) = (s,walk i)" ]
      trees = "0\n1\n3\n(0,(1,0))\n(1,1)\n[7]\n"
  profileWithin "200" (countTree "1 + walk x + walk (PackFix xs)") trees
    (unlines ["(3, 3, 0, 0, 1, 4, 1)", "(7, 5, 1, 1, 257, 6, 3)",
              "(15, 9, 3, 3, 515, 10, 7)", "(15, 9, 3, 3, 519, 16, 11)",
              "(15, 7, 3, 2, 522, 18, 14)", "(35, 19, 8, 8, 541, 37, 33)"])
  profileWithin "200" (countTree "walk (PackFix xs) + walk x + 1") trees
    (unlines ["(3, 3, 0, 0, 1, 4, 1)", "(7, 5, 1, 1, 257, 6, 3)",
              "(15, 9, 3, 3, 521, 16, 13)", "(15, 9, 3, 3, 521, 18, 13)",
              "(15, 7, 3, 2, 522, 18, 14)", "(35, 19, 8, 8, 539, 35, 31)"])
  noFork :| noDefs <- compile nativeBundle dependent
  when ("nl_x86_offer" `elem` concatMap (map relSymbol . elfRelocs) (noFork:noDefs))
    (fail "fork across a transitive data dependency")
  pair :| helpers <- compile nativeBundle independent
  linked pair helpers $ \execute -> do
    (status,out,err) <- execute ["--state","7","--jobs","2","--parallel-stats"] "100000\n100001\n"
    unless (status == ExitSuccess && out == "(100010, 100015)\n(100012, 100018)\n" &&
            map (elem "offers=1" . words) (lines err) == [True,True] &&
            "debits=200006 " `isInfixOf` err && "debits=200008 " `isInfixOf` err)
      (fail ("independent calls: " ++ show (status,out,err)))
    -- Both children allocate wide results. The second record reads
    -- committed state after either a direct join or a serial finish.
    forM_ ["1024","50000"] $ \cells -> do
      actual <- execute ["--state","18446744073709551616","--jobs","4",
                         "--cells",cells] "1000\n1001\n"
      let answers = unlines ["(18446744073709552619, 36893488147419104233)",
                             "(18446744073709552621, 36893488147419104236)"]
      unless (actual == (ExitSuccess,answers,"")) (fail ("wide join: " ++ show actual))
  root :| defs <- compile nativeBundle fib
  linked root defs $ \execute -> do
    let attempt jobs cells budget = execute ["--state","7","--jobs",jobs,
          "--cells",cells,"--instructions",budget] "20\n5\n"
        expected = (ExitSuccess,"(7, 6765)\n(8, 5)\n","")
    forM_ ["1","2","4"] $ \jobs -> do
      forM_ ["1024","50000"] $ \cells -> do
        result <- attempt jobs cells "43783"
        unless (result == expected) (fail ("parallel recovery: " ++ show result))
      (status,out,err) <- attempt jobs "50000" "43782"
      unless (status /= ExitSuccess && out == "(7, 5)\n" && "InstructionLimit" `isInfixOf` err)
        (fail ("parallel rollback: " ++ show (status,out,err)))
    (status,out,err) <- execute ["--state","7","--jobs","4","--cells","1024","--parallel-stats"] "20\n"
    unless (status == ExitSuccess && out == "(7, 6765)\n" &&
            "retries=0 debits=43783 " `isInfixOf` err && "serial_finishes=1" `elem` words err)
      (fail ("parallel allocation fallback: " ++ show (status,out,err)))
  -- Each batch fits individually. The stream allocates almost ten
  -- arenas per record, retaining a wide accumulator across collections.
  batch :| calls <- compile nativeBundle batches
  linked batch calls $ \execute -> do
    let attempt limit = execute ["--jobs","4","--cells","13000",
                                 "--instructions",limit,"--parallel-stats"]
        answers = unlines ["79228162514264346187773507631","79228162514264346192068474927"]
        reclaimed line = "retries=0 debits=64195 " `isInfixOf` line &&
          "serial_finishes=0" `elem` words line && "collections=0" `notElem` words line
    (status,out,err) <- attempt "64195" "32\n32\n"
    unless (status == ExitSuccess && out == answers && map reclaimed (lines err) == [True,True])
      (fail ("parallel collection: " ++ show (status,out,err)))
    -- A late refusal needs the original boundary even after collection.
    (failure,next,report) <- attempt "64194" "32\n2\n"
    unless (failure /= ExitSuccess && next == "73786976294838212467\n" &&
            "InstructionLimit" `isInfixOf` report && "retries=1" `elem` words report)
      (fail ("rollback after collection: " ++ show (failure,next,report)))

-- Read the runtime counters independently of the generated forecast.
checkDispatch :: NonEmpty ElfInput -> String -> [String] -> String -> IO ()
checkDispatch (entry :| bodies) initial inputs reports =
  temporaryFile $ \obj -> temporaryFile $ \exe -> do
    cc <- findCCompiler >>= either fail pure
    BS.writeFile obj (buildElfModule entry bodies)
    callProcess cc ["-std=c99", "-pthread","-O2","-Iruntime/c",obj,"runtime/c/newlang_arena.c",
                    "self-host/MeasureNative.c","-Wl,--wrap=nl_x86_prim2","-o",exe]
    (status,actual,err) <- readProcessWithExitCode exe (initial:inputs) ""
    unless (status == ExitSuccess && null err && length (lines actual) == length inputs
            && length (lines reports) == length inputs) (fail (show (status,actual,err,reports)))
    let counters s = do
          v <- either fail pure (parseVal s)
          pure (spineLen (fstV v),spineLen (fstV (sndV v)),spineLen (sndV (sndV v)))
    forM_ (zip (lines actual) (lines reports)) $ \(observed,report) -> do
      (ticks,live,fresh) <- counters observed
      (time,space,allocation) <- counters report
      unless (ticks == time && live <= space && fresh <= allocation)
        (fail ("native dispatch " ++ observed ++ " exceeds forecast " ++ report))

-- The independent forecast stream must advance the original state. Check
-- each prediction at the exact instruction threshold and one debit below.
forecastChecks :: Runner -> IO ()
forecastChecks run = do
  let src = unlines
        [ "spread n decreasing n"
        , "spread n = if n < 2 then n else spread (n / 2) + spread (n - n / 2)"
        , "step ((s,n),_) = (s+1,spread (n+s))" ]
      compile make source = run (make "Root" [("Root",source)] [("Prelude","")])
      decode = either fail pure . decodeNative "nl_main"
  rejected <- compile forecastBundle loop
  unless (fstV rejected == N 2) (fail "forecast bypassed verification")
  -- A meter debit alone cannot distinguish a size lookup from a whole
  -- traversal in a runtime helper. Check the emitted calls as well.
  let treeClock expr recount expected = do
        let source = unlines
              [ "walk (PackFix []) = 0"
              , "walk (PackFix (x:xs)) = walk x + walk (PackFix xs) + 1"
              , "step (_, (s,i)) = (s," ++ expr ++ ")" ]
        code :| defs <- compile timeBundle source >>= decode
        let calls = map relSymbol (concatMap elfRelocs (code:defs))
        unless (null defs && ("nl_x86_nodes" `elem` calls) == recount)
          (fail ("unexpected tree predictor calls for " ++ expr ++ show calls))
        linked code defs $ \predict -> do
          result <- predict ["--instructions","1"] "8\n[7]\n[1,2,2]\n"
          unless (result == (ExitSuccess,unlines (replicate 3 expected),""))
            (fail ("tree predictor " ++ expr ++ show result))
  treeClock "walk i" False "35"
  -- Count both occurrences of the shared input and the two new links.
  treeClock "walk (PackFix [i,i])" True "75"
  -- Branching recursion with an invariant inner loop. Every non-base
  -- visit pays for two calls, two resumes and a seven-debit helper.
  let nested = unlines
        [ "spin 0 x = x", "spin k x = spin (k-1) (x+1)"
        , "f k decreasing k", "f k = if k < 2 then k else spin 5 (f (k-1) + f (k-2))"
        , "step ((s,n),_) = (s,f n)" ]
  nestedRoot :| nestedBodies <- compile timeBundle nested >>= decode
  linked nestedRoot nestedBodies $ \predict -> do
    result <- predict ["--instructions","23"] "0\n1\n2\n10\n20\n"
    unless (result == (ExitSuccess,"3\n3\n14\n971\n120398\n",""))
      (fail ("nested visit count " ++ show result))
  -- Reverse the children, change the leaf and take the rank directly
  -- from the size header. The no-GC host measures occupied space,
  -- including garbage, so compare it to the cumulative reserve. Test
  -- the serial peak separately by forcing collections in the real step.
  let additive = ["g n decreasing n","g n = if n < 2 then 1 else g (n-2) + g (n-1)"]
      counted = unlines (additive ++ ["step ((_,n),(s,_)) = (s,g n)"])
      ranks = ["0","1","2","6","12","18"]
  additiveStep@(sumRoot :| sumBodies) <- compile nativeBundle counted >>= decode
  sumCost :| sumHelpers <- compile forecastBundle counted >>= decode
  linked sumCost sumHelpers $ \predict -> do
    let report jobs = predict ["--state","42","--jobs",jobs,"--instructions","64"] (unlines ranks)
    serial <- report "1"
    let expected = ["(3, 4, 1)","(3, 5, 2)","(7, 7, 6)","(51, 15, 50)",
                    "(931, 27, 930)","(16723, 39, 16722)"]
    unless (serial == (ExitSuccess,unlines expected,"")) (fail (show serial))
    (status,out,err) <- report "2"
    unless (status == ExitSuccess && null err) (fail (show (status,out,err)))
    checkDispatch additiveStep "42" ranks out
  linked sumRoot sumBodies $ \execute -> do
    result <- execute ["--state","42","--jobs","1","--cells","39"] (unlines ranks)
    unless (result == (ExitSuccess,"1\n1\n2\n13\n233\n4181\n","")) (fail (show result))
  -- Both calls have the same lag. Resetting state compresses the next
  -- boundary. At rank 64 the sum and the compressed output need a limb.
  let repeated = unlines
        ["g n decreasing n","g n = if n < 2 then 1 else g (n-1) + g (n-1)",
         "step ((_,n),_) = (0,g n)"]
  resetRoot :| resetHelpers <- compile forecastBundle repeated >>= decode
  linked resetRoot resetHelpers $ \predict -> do
    result <- predict ["--state","42","--instructions","96"] "6\n6\n64\n"
    let expected = ["(127, 14, 125)","(127, 12, 125)",
                    "(36893488147419103231, 195, 46116860184273879037)"]
    unless (result == (ExitSuccess,unlines expected,"")) (fail (show result))
  -- At state zero, the size header and the payload both compress.
  -- Cross the immediate threshold and two limb boundaries. The reserve
  -- includes operands hidden by compression and stays logarithmic.
  wide :| wideBodies <- compile forecastBundle "step (_,(_,i)) = (0,i)" >>= decode
  linked wide wideBodies $ \predict -> do
    let values = [0,1,2^(63::Int),2^(64::Int),2^(128::Int)+1] :: [Natural]
        -- The final zero of (1,1,0) prints as a list terminator.
        expected = ["[1, 1]","[1, 1]","(1, 8, 3)","(1, 15, 6)","(1, 22, 9)"]
    result <- predict [] (unlines (map show values))
    unless (result == (ExitSuccess,unlines expected,"")) (fail ("wide forecast: " ++ show result))
  -- The two loop parameters move through registers. There is no argument
  -- spine or state pair to construct at each back edge.
  let count = unlines
        [ "count 0 a = a", "count n a = count (n-1) (a+1)"
        , "step ((s,n),_) = (s,count n s)" ]
  counter :| loops <- compile nativeBundle count >>= decode
  when (null loops || any ((== "nl_x86_cons") . relSymbol) (concatMap elfRelocs loops))
    (fail "allocated a tail-call environment")
  linked counter loops $ \execute -> do
    result <- execute ["--state","2","--cells","6","--instructions","1003"] "0\n1\n1000\n"
    unless (result == (ExitSuccess,"2\n3\n1002\n","")) (fail ("fixed loop: " ++ show result))
  meter :| meterBodies <- compile forecastBundle count >>= decode
  linked meter meterBodies $ \predict -> do
    let inputs = ["0","4","120"]
    (status,out,err) <- predict ["--state","2"] (unlines inputs)
    unless (status == ExitSuccess && null err && lines out == ["(3, 6, 3)","(7, 6, 3)","(123, 6, 3)"])
      (fail ("tail transfer incurred allocation: " ++ show (status,out,err)))
    checkDispatch (counter :| loops) "2" inputs out
  -- Compare results, meter debits and cell bounds across suspensions.
  -- The measured run has ample space. The ordinary run must also work
  -- under the tighter limit, including collections while popping frames.
  let suspended name program cells samples reports = do
        let inputs = map fst samples
            expected = unlines (map snd samples)
            source = unlines program
        step@(code :| defs) <- compile nativeBundle source >>= decode
        forecastCode :| helpers <- compile forecastBundle source >>= decode
        linked code defs $ \execute -> do
          result <- execute ["--state","2","--cells",cells] (unlines inputs)
          unless (result == (ExitSuccess,expected,"")) (fail (name ++ show result))
        linked forecastCode helpers $ \predict -> do
          (status,out,err) <- predict ["--state","2","--cells","2000000"] (unlines inputs)
          unless (status == ExitSuccess && null err) (fail (name ++ err))
          checkDispatch step "2" inputs out
          forM_ reports $ \want -> unless (lines out == want) (fail (name ++ out))
          -- Compare the sliced predictor with the independently checked
          -- dispatch count, including shared helpers and mutual recursion.
          clock :| clocks <- compile timeBundle source >>= decode
          ticks <- mapM (either fail (pure . show . spineLen . fstV) . parseVal) (lines out)
          linked clock clocks $ \count -> do
            result <- count ["--state","2","--cells","2000000"] (unlines inputs)
            unless (result == (ExitSuccess,unlines ticks,""))
              (fail (name ++ " instruction forecast " ++ show (result,ticks)))
  -- Same size, different literal. Same code, three inputs. Neither
  -- should introduce a helper. The shared version charges one call.
  forM_ [("+1","n",1),("+2","n",0),("+1","s",0)] $ \(term,arm,countBodies) -> do
    _ :| bodies <- compile nativeBundle (unlines (sharingProgram term arm)) >>= decode
    unless (length bodies == countBodies) (fail ("unexpected sharing for " ++ show (term,arm)))
  suspended "shared decision" (sharingProgram "+1" "n") "6"
    [("1","1"),("5","29"),("11","135")] (Just (replicate 3 "(2, 6, 3)"))
  -- Check serial limits with collection and the cumulative reserve
  -- against the no-GC host. Feeding a computed state to another call
  -- makes an incorrect result visible in the next instruction count.
  let composed name program initial budget cells samples = do
        let source = unlines (additive ++ program)
            (inputs,values,reports) = unzip3 samples
            args = ["--state",initial]
        step@(code :| defs) <- compile nativeBundle source >>= decode
        clock :| helpers <- compile forecastBundle source >>= decode
        linked code defs $ \execute -> do
          result <- execute (args ++ ["--cells",cells]) (unlines inputs)
          unless (result == (ExitSuccess,unlines values,"")) (fail (name ++ show result))
        linked clock helpers $ \predict -> do
          let runForecast jobs = predict (args ++ ["--instructions",budget,"--jobs",jobs]) (unlines inputs)
          serial <- runForecast "1"
          unless (serial == (ExitSuccess,unlines reports,"")) (fail (name ++ show serial))
          (status,out,err) <- runForecast "2"
          unless (status == ExitSuccess && null err) (fail (name ++ show (status,out,err)))
          checkDispatch step initial inputs out
      accumulating update = ["go 0 x = x","go k x = " ++ update,"step ((s,n),_) = (go n s,g s)"]
  composed "result becomes state" ["step ((s,n),_) = (g n,g s)"] "2" "50" "29"
    [("6","2","(57, 16, 55)"),("0","377","(1509, 29, 1506)"),("2","1","(9, 8, 7)")]
  composed "branch selects both fields"
    ["step ((s,n),_) = if n < 2 then (g s,n) else (g n,s)"] "2" "48" "29"
    [("6","2","(51, 15, 50)"),("1","1","(1507, 29, 1506)"),
     ("3","377","(11, 9, 10)"),("0","0","(11, 9, 10)")]
  -- The wide literal requires local pricing with a paid outer slot.
  -- Its sibling still has to finish within the small predictor budget.
  composed "local expression fallback"
    ["step ((s,n),_) = (s,if n < 10 then g n + 18446744073709551616 else g n)"]
    "2" "50" "39" [("6","18446744073709551629","(51, 20, 55)"),("18","4181","(16723, 39, 16722)")]
  let countBody expr = ["walk (PackFix []) = 0","walk (PackFix (x:xs)) = " ++ expr,
                        "step (_, (s,i)) = (s,walk i)"]
      tree = countBody "1 + walk x + walk (PackFix xs)"
      links = countBody "1 + walk (PackFix xs)"
      tailLinks seed = ["go (PackFix []) a = a","go (PackFix (_:xs)) a = go (PackFix xs) (a+1)",
                        "step ((s,_),(_,i)) = (s,go i " ++ seed ++ ")"]
  composed "compressed tree stack" tree "42" "24" "7"
    [("0","0","(3, 4, 1)"),("1","1","(7, 6, 3)"),("1000","1000","(4003, 7, 2001)")]
  composed "ordinary tree stack" tree "42" "32" "21"
    [("[7]","8","(35, 21, 33)"),("[1,2,2]","8","(35, 18, 34)")]
  composed "opposite child order" (countBody "walk (PackFix xs) + walk x + 1") "42" "24" "20"
    [("8","8","(35, 20, 33)")]
  -- Ten levels of two-link frames above 511 ordinary input cells.
  let balanced = iterate (\x -> "(" ++ x ++ "," ++ x ++ ")") "0" !! 10
  composed "balanced tree stack" tree "42" "2200" "536"
    [(balanced,"1023","(4095, 536, 4094)")]
  composed "empty frames" links "42" "32" "8"
    [("1000","1000","(2003, 5, 2)"),("[1,2,2]","3","(9, 8, 2)")]
  composed "tail spine" (tailLinks "0") "42" "32" "8"
    [("1000","1000","(1003, 5, 2)"),("[1,2,2]","3","(6, 8, 2)")]
  composed "tail spine crosses immediate limit" (tailLinks "s") "9223372036854775807" "32" "8"
    [("2","9223372036854775809","(5, 8, 5)")]
  composed "wide tail spine"
    ["go x (PackFix []) = x","go x (PackFix (_:xs)) = go (5+x) (PackFix xs)",
     "step ((s,_),(_,i)) = (s,go s i)"]
    "18446744073709551608" "40" "15"
    [("2","18446744073709551618","(5, 11, 6)"),("[1,2,2]","18446744073709551623","(6, 15, 8)"),
     ("1000","18446744073709556608","(1003, 12, 2002)")]
  let extend = "extendTree a (PackFix xs) = prependLeaves a xs"
      foldHeads expr = [extend,"go (PackFix []) a = a",
                        "go (PackFix (x:xs)) a = " ++ expr,"step (_, (s,i)) = (s,go i s)"]
      sumHeads args = foldHeads ("go (PackFix xs) (extendTree " ++ args ++ ")")
      rightSum = foldHeads "extendTree (go (PackFix xs) a) x"
  composed "carried sum" (sumHeads "a x") "18446744073709551608" "80" "14"
    [("0","18446744073709551608","(3, 8, 3)"),("[8]","18446744073709551616","(4, 11, 5)"),
     ("[1,2,5]","18446744073709551616","(6, 14, 7)"),
     ("(9,1)","18446744073709551617","(5, 13, 7)"),
     ("(9,1000)","18446744073709551617","(1004, 13, 2005)")]
  -- A tree on the left makes addition build ordinary pairs.
  composed "tree seed" (sumHeads "a x") "[1]" "200" "9"
    [("[1]","[0, 1]","(4, 9, 4)")]
  composed "head on the left" (sumHeads "x a") "2" "200" "11"
    [("[[1,2]]","[0, 0, 1, 2]","(4, 11, 5)")]
  -- Equal sums can cross the first limb boundary at different
  -- resumes. The stack compresses only up to its first saved nonzero.
  composed "saved heads"
    [extend,"go (PackFix []) = PackFix []","go (PackFix (x:xs)) = extendTree (go (PackFix xs)) x",
     "step (_, (s,i)) = (s,go i)"] "42" "80" "17"
    [("1000","0","(2003, 5, 2)"),("[0,1]","1","(7, 9, 4)"),("[1,0]","1","(7, 10, 6)"),
     ("[9223372036854775807,1,1]","9223372036854775809","(9, 16, 9)"),
     ("[1,1,9223372036854775807]","9223372036854775809","(9, 17, 10)")]
  composed "invariant right seed" rightSum "18446744073709551608" "80" "20"
    [("0","18446744073709551608","(3, 8, 3)"),("[1,2,5]","18446744073709551616","(9, 20, 13)"),
     ("[8,0]","18446744073709551616","(7, 16, 10)"),("[0,8]","18446744073709551616","(7, 16, 9)")]
  composed "right fold tree seed" rightSum "[1]" "300" "11"
    [("[1]","[0, 1]","(5, 11, 6)")]
  composed "changing right seed" (foldHeads "extendTree (go (PackFix xs) x) x") "2" "300" "13"
    [("[[1,2]]","[0, 0, 1, 2]","(5, 13, 7)")]
  -- Crossing 2^64 increases the live bound once for each of two
  -- successive sums. Later trips reuse that same serial reserve.
  composed "wide counter"
    ["go x 0 = x","go x n = go (5+x) (n-1)","step ((s,n),_) = (s,go s n)"]
    "18446744073709551608" "32" "12"
    [("0","18446744073709551608","(3, 7, 2)"),("1","18446744073709551613","(4, 9, 4)"),
     ("2","18446744073709551618","(5, 11, 6)"),("1000","18446744073709556608","(1003, 12, 2002)")]
  -- The remainder bounds the next iteration. A large initial seed
  -- can still make both the product and sum allocate on the first.
  let modular expr result = ["go 0 x = x","go k x = go (k-1) (" ++ expr ++ ")",
                             "step ((s,n),_) = " ++ result]
      mix = modular "(x * 48271 + k) % 2147483647" "(s,go n s)"
  composed "bounded arithmetic" mix "42" "32" "6"
    [("0","42","(3, 6, 3)"),("1000","20345285","(1003, 6, 3)")]
  composed "wide intermediate" mix "9223372036854775807" "300" "10"
    [("1","48272","(4, 10, 7)"),("3","1839308811","(6, 10, 7)")]
  -- The final numeral fits, but compressing the output pair adds one.
  composed "wide compressed output"
    (modular "(x % 2) + 9223372036854775806" "(0,go n s)") "1" "200" "8"
    [("1","9223372036854775807","(4, 6, 3)")]
  -- The same value flows to both fields. Its exact value determines
  -- the next record's countdown even though the update stays small.
  composed "modular state"
    (modular "(x * x + k) % 11" "let r = go s n in (r,r)") "2" "600" "6"
    [("1","10","(5, 6, 3)"),("3","6","(13, 6, 3)"),("0","6","(9, 5, 2)")]
  -- A repeated child invalidates the schedule. Changing the increment
  -- preserves the schedule but invalidates the result equation.
  suspended "overlapping children" (countBody "1 + walk x + walk x") "24"
    [("[7]","3"),("8","1")] Nothing
  suspended "different increment" (countBody "2 + walk x + walk (PackFix xs)") "40"
    [("8","16"),("[7]","16")] Nothing
  composed "two invariant calls" (accumulating "go (k-1) (g 3 + x + g 4)") "2" "60" "25"
    [("1","2","(38, 15, 34)"),("0","89","(357, 25, 356)")]
  composed "wide accumulator"
    ["go 0 x = x","go k x = go (k-1) (g 6 + x + g 8)","step ((s,n),_) = (go n s,s)"]
    "9223372036854775807" "64" "27"
    [("1","9223372036854775807","(188, 25, 187)"),("2","9223372036854775854","(373, 27, 371)"),
     ("0","9223372036854775948","(3, 8, 3)")]
  -- A full batch and a scalar remainder go through the same callback.
  -- The zero head also checks compression of the argument spine.
  composed "summaries inside a map"
    ["work [] = []","work (x:xs) = g x : work xs",
     "step ((s,n),_) = (s,work [0,1,n,n+1,n+2])"] "42" "600" "53"
    [("0","[1, 1, 1, 1, 2]","(30, 27, 26)"),
     ("12","[1, 1, 233, 377, 610]","(4894, 53, 4892)")]
  -- The count of each child changes on every back edge. Only the
  -- outer loop needs the ordinary recurrence.
  composed "changing nested call"
    ["go 0 a = a","go k a = go (k-1) (a + g k)","step ((s,n),_) = (s,go n s)"]
    "42" "1200" "58" [("0","42","(3, 6, 3)"),("18","10986","(43761, 58, 43725)")]
  -- A nested output-only shortcut would corrupt the next iteration
  -- and the next record. Calls from the recurrence need real values.
  composed "exact nested state"
    ["go 0 a = a","go k a = go (k-1) ((a * a + k) % 11)",
     "walk 0 x = x","walk n x = walk (n-1) (go x n)","step ((s,n),_) = (walk n s,g s)"]
    "2" "1100" "29"
    [("1","2","(14, 11, 10)"),("2","89","(379, 29, 360)"),("3","5","(41, 19, 26)")]
  -- Failing the additive loop check still permits each child summary.
  composed "duplicate contribution" (accumulating "let a = g 3 in go (k-1) (a + x + a)")
    "2" "120" "21" [("1","2","(20, 12, 17)"),("0","34","(137, 21, 136)")]
  composed "discarded accumulator" (accumulating "go (k-1) (g 4)")
    "2" "100" "15" [("1","2","(28, 14, 25)"),("0","8","(33, 15, 32)")]
  -- A visit equation alone cannot bound arbitrary leaf values.
  suspended "unbounded leaf"
    ["g n decreasing n","g n = if n < 2 then 9223372036854775808 else g (n-2) + g (n-1)",
     "step ((_,n),(s,_)) = (s,g n)"]
    "64" [("2","18446744073709551616"),("6","119903836479112085504")] Nothing
  -- Only the result is live. Repeated empty frames compress into a
  -- numeral, so a thousand pending additions fit in the same five cells.
  suspended "empty continuation"
    ["f 0 = 0", "f n = 1 + f (n-1)", "step ((s,n),_) = (s,f n)"]
    "5" [("1","1"),("1000","1000")]
    (Just ["(5, 5, 2)","(2003, 5, 2)"])
  -- x and y survive the choice in that order. The predicate and the
  -- other operands of the recursive calls must disappear at the jump.
  suspended "branch captures"
    [ "go 0 a b = a - b", "go n a b ="
    , "  let x = a + n", "      y = b + n"
    , "      child = if n < 3 then go (n-1) x b else go (n-1) a y"
    , "  in child + x + 2*y", "step ((s,n),_) = (s,go n s 3)" ]
    "43" [("1","11"),("3","56"),("12","1472")]
    (Just ["(5, 10, 7)","(9, 16, 13)","(27, 43, 40)"])
  suspended "different member arities"
    [ "f n decreasing n", "f 0 = 1", "f n = g (n-1) n + n"
    , "g n a decreasing n", "g 0 a = a", "g n a = f (n-1) + a"
    , "step ((s,n),_) = (s,(f n,g n s))" ]
    "40" [("1","(2, 3)"),("3","(8, 7)"),("12","(85, 74)")] Nothing
  suspended "wide captures under collection"
    [ "f 0 x = x", "f n x = let p = x + n in f (n-1) p + p"
    , "step ((s,n),_) = (s,f n 18446744073709551617)" ]
    "52" [("12","239807672958224171749")] Nothing
  -- Consecutive inputs are the two operands. Include a product that
  -- crosses only bit 63 and one whose low 64 bits are zero.
  let half = 2^(32::Int) :: Natural
      limit = 2^(63::Int)
      operands = [0,1,limit-1,1,limit-1,limit-1,half,half,half,half `div` 2,
                  limit,1,limit+1,limit+1,2^(128::Int)+1,0,3,2]
      sample x y =
        let result = [x+y,x*y,x-min x y,y-min x y,if x < y then 1 else 2,if x == y then 3 else 4]
        in (show y,showVal (foldr1 pairV (map N result)))
  suspended "immediate arithmetic and overflow"
    ["step ((s,n),_) = (n,(s+n,s*n,s-n,n-s,if s < n then 1 else 2,if s == n then 3 else 4))"]
    "128" (zipWith sample (2:operands) operands) Nothing
  -- Count DIV R8 in these small fixtures. Checking only the outputs
  -- would also pass if both projections still ran separate divisions.
  let countDivides bytes = case BS.breakSubstring (BS.pack [0x49,0xf7,0xf0]) bytes of
        (_,rest) | BS.null rest -> 0 :: Int
                 | otherwise -> 1 + countDivides (BS.drop 3 rest)
      checkDivides expected source = do
        code :| defs <- compile nativeBundle source >>= decode
        let actual = sum (map (countDivides . elfText) (code:defs))
        unless (actual == expected) (fail ("DIV count " ++ show actual ++ " for " ++ source))
      divisor = 2^(80::Int)
      terms = operands ++ [divisor*divisor + divisor - 1,divisor-1]
      division = "step ((s,n),_) = let d = n+1 in (n,(s / d,s % d))"
      reversed = "step ((s,n),_) = let d = n+1 in (n,(s % d,s / d))"
      divide pair x y = let (q,r) = divMod x (y+1) in (show y,showVal (pair (N q) (N r)))
  checkDivides 1 division
  checkDivides 1 reversed
  suspended "shared division" [division] "128" (zipWith (divide pairV) (2:terms) terms) Nothing
  suspended "remainder first" [reversed] "128" (zipWith (divide (flip pairV)) (2:terms) terms) Nothing
  -- The new local at index zero must not alias an older operand.
  checkDivides 2 "step ((s,n),_) = let q = n / 3 in (s,(q,q % 3))"
  checkDivides 2 "step ((s,n),_) = (s,(n / 3,s % 3))"
  checkDivides 2 "step ((s,n),_) = (s,(n / 3,n % 5))"
  checkDivides 2 "step ((s,n),_) = (s,(n / 3,n / 3))"
  let loopParts = [ "go 0 x = x", "go n x = go (n-1) (x % 7 + x / 7)"
                  , "step ((s,n),_) = (s,go n (s+100))" ]
  checkDivides 1 (unlines loopParts)
  suspended "shared division in a transfer" loopParts "16" [("1","18"),("2","6")] Nothing
  -- Only the output and state pairs can allocate. The second output
  -- compresses to a numeral because its quotient is zero.
  suspended "division without intermediate pairs"
    ["step ((s,n),_) = (s,(n / (s+1),n % (s+1)))"]
    "5" [("11","(3, 2)"),("2","3")] (Just ["(1, 5, 2)","(1, 4, 1)"])
  -- Collect while saving a second two-limb product. At three cells
  -- both products cannot survive, and refusal must roll back the state.
  products :| productBodies <- compile nativeBundle "step ((s,n),_) = (s+1,(s*n,n*n))" >>= decode
  linked products productBodies $ \execute -> do
    let attempt cells = execute ["--cells",cells,"--state",show half] (show half ++ "\n1\n")
    ok <- attempt "6"
    unless (ok == (ExitSuccess,"(18446744073709551616, 18446744073709551616)\n(4294967297, 1)\n",""))
      (fail ("overflow under collection: " ++ show ok))
    (status,out,err) <- attempt "3"
    unless (status /= ExitSuccess && "Exhausted" `isInfixOf` err && out == "(4294967296, 1)\n")
      (fail ("overflow rollback: " ++ show (status,out,err)))
  -- Four simultaneous assignments use the volatile registers. Five
  -- require scratch slots. Both must preserve a cycle and duplicates.
  let rotate = unlines
        [ "turn 0 x y z = (x,(y,z))", "turn n x y z = turn (n-1) y z x"
        , "step ((s,n),_) = (s,turn n s 3 5)" ]
  rot :| rotBodies <- compile nativeBundle rotate >>= decode
  linked rot rotBodies $ \execute -> do
    result <- execute ["--state","2"] "0\n1\n2\n3\n"
    unless (result == (ExitSuccess,"(2, 3, 5)\n(3, 5, 2)\n(5, 2, 3)\n(2, 3, 5)\n",""))
      (fail ("parallel copy: " ++ show result))
  let many = unlines
        [ "turn 0 x y z w = (x,(y,(z,w)))", "turn n x y z w = turn (n-1) y z x x"
        , "step ((s,n),_) = (s,turn n s 3 5 7)" ]
  shuffle :| shuffleBodies <- compile nativeBundle many >>= decode
  linked shuffle shuffleBodies $ \execute -> do
    result <- execute ["--state","2"] "0\n1\n2\n"
    unless (result == (ExitSuccess,"(2, 3, 5, 7)\n(3, 5, 2, 2)\n(5, 2, 3, 3)\n",""))
      (fail ("parallel copy with scratch slots: " ++ show result))
  -- A wide literal can collect while earlier operands are staged.
  let spill = unlines
        [ "f 0 x y = (x,y)", "f n x y = f (n-1) y 18446744073709551617"
        , "step ((s,n),_) = (s,f n s s)" ]
  move :| moveBodies <- compile nativeBundle spill >>= decode
  linked move moveBodies $ \execute -> do
    result <- execute ["--state","2","--cells","24"] "1\n40\n"
    unless (result == (ExitSuccess,"(2, 18446744073709551617)\n(18446744073709551617, 18446744073709551617)\n",""))
      (fail ("collecting parallel copy: " ++ show result))
  let arithmetic = "step ((s,n),_) = (n,(n*s,(n/(s+1),(n%(s+1),(n-s,n+s)))))"
  arithmeticStep <- compile nativeBundle arithmetic >>= decode
  cost :| costBodies <- compile forecastBundle arithmetic >>= decode
  linked cost costBodies $ \predict -> do
    let inputs = map show ([2^(63::Int),2^(64::Int),2^(128::Int)+1,0] :: [Natural])
    (status,out,err) <- predict ["--state","2"] (unlines inputs)
    unless (status == ExitSuccess && null err) (fail (show (status,out,err)))
    checkDispatch arithmeticStep "2" inputs out
  entry :| bodies <- compile nativeBundle src >>= decode
  clock :| helpers <- compile forecastBundle src >>= decode
  linked clock helpers $ \predict -> linked entry bodies $ \execute -> do
    let inputs = [0,2,7,0] :: [Natural]
    (status,out,err) <- predict ["--cells","20000"] (unlines (map show inputs))
    unless (status == ExitSuccess && null err && length (lines out) == length inputs)
      (fail ("forecast failed: " ++ show (status,out,err)))
    checkDispatch (entry :| bodies) "0" (map show inputs) out
    forM_ (zip3 [0..] inputs (lines out)) $ \(s,n,line) -> do
      report <- either fail pure (parseVal line)
      let ticks = spineLen (fstV report)
          cells = spineLen (fstV (sndV report))
          fresh = spineLen (sndV (sndV report))
          checkAt k = execute ["--instructions",show k,"--state",show s,"--cells",show cells] (show n ++ "\n")
      unless (ticks > 0 && cells >= fresh && fresh > 0) (fail ("invalid native report " ++ line))
      ok <- checkAt ticks
      unless (ok == (ExitSuccess,show (n+s) ++ "\n","")) (fail (show (s,n,report,ok)))
      (bad,refused,why) <- checkAt (ticks-1)
      unless (bad /= ExitSuccess && null refused && "InstructionLimit" `isInfixOf` why)
        (fail ("inexact forecast: " ++ show (s,n,report,bad,refused,why)))

small :: IO ()
small = do
  machineCosts
  compiler <- loadStep "self-host/BuildMain.tel"
  let run = Host.fromCore (cStep compiler)
      swap = "step (_, (s,i)) = (i,s)"
      verifyOnly src = run (checkBundle "Root" [("Root",src)] [("Prelude","")])
      example src expected = do
        putStrLn src
        result <- build run (tiny src)
        check result [(boundary (N n) (N m),expected n m) | (n,m) <- [(0,0),(4,3),(5,1)]]
  nativeChecks run
  library <- verifyOnly "id x = x"
  unless (library == pairV zeroV zeroV) (fail ("library check failed " ++ diagnostic library))
  reject run 14 "id x = x"
  forM_ [("law wrong x = x + 1 == x",99),("step ((n,_),_) = (n / 0,0)",93)] $ \(src,k) -> do
    reply <- verifyOnly src
    unless (fstV reply == N 2 && map (fst . row) (fromListV (sndV reply)) == [80,k])
      (fail ("unexpected check reply " ++ diagnostic reply))
  -- Independent execution of the bootstrap in the two seed interpreters.
  result <- runBoth compiler swap (tiny swap)
  unless (isLeft (decodeStep result) && isLeft (decodeDigits result) &&
          isLeft (decodeBuild (listV [zeroV,listV [N 1,N 1,N 9,zeroV,N 1],N 3])))
    (fail "accepted a mismatched artifact header or missing predictor")
  artifacts <- either fail pure (decodeBuild result) >>= roundTrip
  let cells = [zeroV,N 3,pairV (N 2) zeroV,listV [N 4,N 1,N 7]]
  check artifacts [(boundary a b,pairV b a) | a <- cells,b <- cells]
  let large = 2^(96 :: Int)
  check artifacts [(boundary zeroV (N large),pairV (N large) zeroV)]
  -- Straddle digit boundaries, and make the result too large to scan
  -- one logical spine cell at a time.
  products <- build run (tiny "step ((n,m),_) = (n*m+n,n/(m+1))")
  check products [(boundary (N n) (N m),pairV (N (n*m+n)) (N (n `div` (m+1))))
                 | n <- [7,8,9,large-1,large,large+1], m <- [0,3,large]]
  smoke run 90
  recursiveCallbacks run
  -- Charge the split loop and both returns on odd and even inputs.
  spread <- build run (tiny (unlines
    [ "spread n decreasing n"
    , "spread n = if n < 2 then n else spread (n/2) + spread (n-n/2)"
    , "step ((n,_),_) = (spread n,0)" ]))
  check spread [(boundary (N n) zeroV,pairV (N n) zeroV) | n <- [0,1,2,7,16,31]]
  -- Each child decreases but the two ranks overlap. Linear fuel
  -- would stop the machine before it could return all 256 leaves.
  overlap <- build run (tiny (unlines
    [ "f n decreasing n", "f 0 = 1", "f n = f (n-1) + f (n-1)"
    , "step ((n,_),_) = (f n,0)" ]))
  check overlap [(boundary (N 8) zeroV,numbers 256 0)]
  example "step ((n,m),_) = (n / (m+1),n % (m+1))" $ \n m ->
    pairV (N (n `div` (m+1))) (N (n `mod` (m+1)))
  example "step ((n,m),_) = (n*m+1,if n == m then 87 else n-m)" $ \n m ->
    pairV (N (n*m+1)) (N (if n == m then 87 else n - min n m))
  example "step ((n,_),_) = (f n,0); f 0 = 1; f n = g (n-1); g 0 = 2; g n = f (n-1)" $ \n _ ->
    numbers (if even n then 1 else 2) 0
  example "step ((n,_),_) = (f n,0); f 0 = 1; f n = f (n-1)+f (n-1)" $ \n _ ->
    pairV (N (2^n)) zeroV
  example "step ((n,m),_) = (g n m,0); g a b decreasing b; g a 0 = a; g a b = g b (a%b)" $ \n m ->
    pairV (N (gcd n m)) zeroV
  example "step ((n,m),_) = (g (n,m),0); g (a,b) decreasing b; g (a,0) = a; g (a,b) = g (b,a%b)" $ \n m ->
    pairV (N (gcd n m)) zeroV
  example (unlines
    [ "data T = E | B T T"
    , "size E = 0"
    , "size (B l r) = 1 + size l + size r"
    , "grow 0 t = t"
    , "grow n t = grow (n-1) (B t t)"
    , "step ((n,_),_) = (size (grow n E),0)" ]) $ \n _ ->
    pairV (N (2^n-1)) zeroV
  example "step ((n,m),_) = (f [n,m],0); f [] = 0; f (x:xs) = (if x > 2 then f xs else 4) + x" $ \n m ->
    pairV (N (n + if n > 2 then m + (if m > 2 then 0 else 4) else 4)) zeroV
  trees <- build run (tiny "step (_, (s,i)) = (same i s,withNat 0 (\\x -> x+1) i)")
  check trees [(boundary a b,pairV (if a == b then N 1 else zeroV) (maybe zeroV (N . (+1)) (asNat b)))
               | a <- cells,b <- cells]
  reject run 93 "step ((n,m),_) = (n/m,0)"
  reject run 99 "step = snd; law bad x = x+1 == x"
  putStrLn "Matched step execution and bounded measured digits costs"

forExamples :: [String] -> (String -> [(String,String)] -> (Val -> Val) -> IO ()) -> IO ()
forExamples names test = do
  let dir = "examples/surface"
  files <- readSources dir
  let available = [n | (n,src) <- files,any ("step " `isPrefixOf`) (lines src)]
  forM_ (if null names then available else names) $ \name -> do
    putStrLn name
    ref <- compileFile (dir </> name <.> "tel") >>= either fail pure
    test name files (evalWith True (cStep ref))

examples :: Runner -> [String] -> IO ()
examples run names = forExamples names $ \name files expected -> do
  artifacts <- build run (bundle name files libraryFiles)
  let inputs = [zeroV,N 2,listV [N 1,N 3,N 5],numbers 2 1]
      inputsFor s = [boundary s i | i <- inputs]
      resumed = fstV (expected (boundary (N 2) (N 1)))
  check artifacts [(x,expected x) | x <- inputsFor (N 2) ++ inputsFor resumed]

-- Run the standalone compiler, then link and run its actual reply.
nativeExamples :: FilePath -> [String] -> IO ()
nativeExamples compiler names = do
  unless (arch == "x86_64" && os == "linux") (fail "native examples require x86-64 Linux")
  selected <- Host.load (Host.Selection compiler Nothing)
  forExamples names $ \name files expected -> do
    reply <- selected (nativeBundle name files libraryFiles)
    unless (isZero (fstV reply)) (fail (diagnostic reply))
    entry :| bodies <- either fail pure (decodeNative "nl_main" reply)
    linked entry bodies $ \execute -> do
      let inputs = [zeroV,N 2,listV [N 1,N 3,N 5],numbers 2 1,listV [N 2,N 8],N 3,zeroV]
          advance s i = let r = expected (boundary s i) in (fstV r,sndV r)
          answers = snd (mapAccumL advance (N 2) inputs)
      result <- execute ["--state","2","--instructions","1000000000","--cells","1000000"]
                        (unlines (map showVal inputs))
      unless (result == (ExitSuccess,unlines (map showVal answers),""))
        (fail (name ++ " expected " ++ show answers ++ ", got " ++ show result))

-- Check the particular diagnostic. A work limit or a different
-- rejection is a regression even if both compilers reject the file.
negativeTags :: [(String,Int)]
negativeTags = [(name,tag) | (tag,names) <-
  [ (14, ["bad_unbound"])
  , (60, ["bad_area","bad_post"])
  , (61, ["bad_fundata"])
  , (89, ["bad_fuel_cycle"])
  , (90, ["bad_circular_measure","bad_cyclic","bad_erased_call","bad_loop",
          "bad_match_capture","bad_match_parent","bad_measure","bad_mutual_positions","bad_proof_cycle"])
  , (91, ["bad_closure","bad_mutual_closure"])
  , (92, ["bad_cover","bad_shadow_nomatch"])
  , (93, ["bad_mod"])
  , (96, ["bad_add_overflow","bad_ann","bad_branch_fact","bad_induct","bad_induct_base",
          "bad_induct_capture","bad_induct_length","bad_induct_step","bad_integer_interval",
          "bad_integer_witness","bad_known_guard","bad_match_obligation","bad_nested_annotation",
          "bad_remainder_branch","bad_reversed_remainder","bad_text_range","bad_text_surrogate"])
  ], name <- names]

data CaseResult = Matched Int | Rejected

cases :: Runner -> [String] -> IO ()
cases run names = do
  let dir = "test/cases"
  files <- readSources dir
  let allCases = [n | (n@(c:_),_) <- files, isLower c]
  results <- forM (if null names then allCases else names) $ \name -> do
    putStrLn name
    src <- maybe (fail ("unknown case " ++ name)) pure (lookup name files)
    let directive prefix = [s | line <- lines src, Just s <- [stripPrefix prefix line]]
        inputs = directive "-- input: "
        outputs = directive "-- output: "
        problem msg = fail (name ++ " " ++ msg)
    seed <- compileFile (dir </> name <.> "tel")
    reply <- run (bundle name files libraryFiles)
    let accepted = isZero (fstV reply)
        rejected = case (lookup name negativeTags, map row (fromListV (sndV reply))) of
          (Just tag,[(80,owner),(k,_)]) | fstV reply == N 2 && decodeText owner == name && tag == k -> pure ()
          _ -> problem ("unexpected rejection " ++ diagnostic reply)
    case (directive "-- expect-error: ",seed) of
      ([msg],Left err) | isInfixOf msg err ->
        if accepted then problem "accepted invalid program" else rejected >> pure Rejected
      ([],Right reference) -> do
        unless accepted (problem ("unexpected rejection " ++ diagnostic reply))
        unless (length inputs == length outputs && not (null inputs)) (problem "bad test directives")
        (code,_) <- either problem pure (decodeBuild reply)
        Matched <$> either problem pure (compareStream (cStep reference) code inputs outputs)
      (_,Left err) -> problem ("unexpected seed error " ++ err)
      _ -> problem "seed accepted an invalid case or malformed directives"
  let counts = [n | Matched n <- results]
  putStrLn ("Matched " ++ show (length counts) ++ " programs on " ++ show (sum counts) ++
            " steps, " ++ show (length [() | Rejected <- results]) ++ " rejections")

-- Each bootstrap stage runs in a fresh process. Freeze the source before
-- compiling stage 1, including the exact library texts in the request.
type Snapshot = ([(String,String)],[(String,String)])

change :: Snapshot -> Snapshot
change (files,libs) = (map edit files,libs)
  where
    edit ("Ranks",src) = ("Ranks",replaceTag src)
    edit file = file
    replaceTag [] = error "missing recursive diagnostic"
    replaceTag text@(c:cs) = case stripPrefix "Invalid p 90 n" text of
      Just rest -> "Invalid p 190 n" ++ rest
      Nothing -> c:replaceTag cs

stage :: FilePath -> String -> IO ()
stage dir label = do
  let file name = dir </> name
      readCore name = readFile (file (name ++ ".core")) >>= either fail pure . parseTerm
      out = file label
  (files,libs) <- read <$> readFile (file "snapshot") :: IO Snapshot
  if label == "one" then do
    compiler <- loadStep (file "src" </> "BuildMain.tel")
    writeFile (out ++ ".core") (printTerm "step" (cStep compiler))
  else do
    source <- readCore (if label == "two" then "one" else "two")
    let (sources,library) = if label == "changed" then change (files,libs) else (files,libs)
    (code,clock) <- build (Host.fromCore source) (bundle "BuildMain" sources library)
    writeFile (out ++ ".core") (printTerm "step" code)
    writeFile (out ++ ".cost.core") (digitsFile clock)
    parsed <- readCore label
    price <- readFile (out ++ ".cost.core") >>= either fail pure . parsePredictor
    let stepId = termId parsed
        costId = termId (predictionTerm price)
        ids = show (stepId,costId,predictionModel price,schema price)
    unless (stepId == termId code && costId == termId clock &&
            predictionModel price == Digits && schema price == Standard)
      (fail ("invalid saved artifacts at " ++ label))
    putStrLn (label ++ " " ++ ids)
    writeFile (out ++ ".ids") ids
    smoke (Host.fromCore parsed) (if label == "changed" then 190 else 90)
    when (label == "two") (compilerCost (parsed,predictionTerm price))

rebuild :: FilePath -> IO ()
rebuild dir = do
  exe <- getExecutablePath
  createDirectory dir
  createDirectory (dir </> "src")
  files <- readSources "self-host"
  forM_ files $ \(name,src) -> writeFile (dir </> "src" </> name <.> "tel") src
  writeFile (dir </> "snapshot") (show (files,libraryFiles))
  forM_ ["one","two","three","changed"] $ \label -> callProcess exe ["--stage",dir,label]
  expected <- readFile (dir </> "two.ids")
  actual <- readFile (dir </> "three.ids")
  changed <- readFile (dir </> "changed.ids")
  unless (expected == actual) (fail "self-build identities differ")
  when (expected == changed) (fail "edited source did not change the compiler")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let withCompiler Nothing f = loadStep "self-host/BuildMain.tel" >>= f . Host.fromCore . cStep
      withCompiler (Just path) f = Host.load (Host.Selection path Nothing) >>= f
      options path ["--native"] = withCompiler path nativeChecks
      options path ("--cases":names) = withCompiler path (\run -> cases run names)
      options path ("--typed":dir:names) = withCompiler path (\run -> typedParity run dir names)
      options _ _ = fail "expected --native, --cases [NAME ...] or --typed DIR [--rejects] [NAME ...]"
  case args of
    [] -> small
    "--compiler":path:rest -> options (Just path) rest
    ["--native"] -> options Nothing args
    "--cases":_ -> options Nothing args
    "--typed":_ -> options Nothing args
    "--native-examples":exe:names -> nativeExamples exe names
    "--examples":names -> do
      seed <- loadStep "self-host/BuildMain.tel"
      examples (Host.fromCore (cStep seed)) names
    ["--cost",base] -> do
      code <- readFile (base ++ ".core") >>= either fail pure . parseTerm
      price <- readFile (base ++ ".cost.core") >>= either fail pure . parsePredictor
      unless (predictionModel price == Digits && schema price == Standard)
        (fail "expected a standard digits predictor")
      compilerCost (code,predictionTerm price)
    ["--rebuild",dir] -> rebuild dir
    ["--stage",dir,label] | label `elem` ["one","two","three","changed"] -> stage dir label
    _ -> fail "usage: build-test [[--compiler PATH] (--native | --cases | --typed DIR [--rejects]) [NAME ...] | --examples [NAME ...] | --native-examples EXE [NAME ...] | --cost COMPILER_BASE | --rebuild NEW_DIRECTORY]"
