-- End-to-end checks for the compiler on source bundles.
module Main (main) where

import Checks
import Control.Monad (forM, forM_, unless, when, zipWithM_)
import GraphReply (Definition(..), decodeGraph)
import Backend.X86 (linkObject, linkObjects, withTempDir)
import Backend.X86.Runtime (arenaObject)
import Backend.X86.Toolchain (compileC)
import Backend.X86.ELF (ElfInput, buildElfModule, elfRelocs, elfBitmap, elfSlots, elfText)
import Backend.X86.ELF (relSymbol)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.List.NonEmpty (NonEmpty(..))
import qualified Fixtures
import Data.Either (isLeft)
import Data.List (intercalate, isInfixOf, isPrefixOf, stripPrefix)
import Numeric (showHex)
import Numeric.Natural (Natural)
import System.Environment (getArgs)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), (<.>))
import System.Info (arch, os)
import System.IO (hSetBuffering, BufferMode(..), stdout)
import System.IO.Unsafe (unsafePerformIO)
import System.Process (readProcessWithExitCode)
import Runtime.Primitive (Prim(PDivmod,PEq,PLt,PMonus), allPrims, primVal)
import Runtime.Value
import qualified CompilerHost as Host
import NativeReply (decodeNative, decodeBuild)
import SourceBundle
import qualified StepChecks
import StepChecks (loadClient)
import TypedChecks (typedChecks, compareStream, traceNative)
import qualified Corpus
import qualified Oracle
import Store.SHA256 (sha256)
import Runtime.Image (runImage, prepareInput, snapshot)
import BundledCompiler (compilerImage)

type Runner = Host.Compiler
reject :: Runner -> Int -> String -> IO ()
reject run tag src = do
  r <- run (nativeBundle "Root" [("Root",src)] [("Prelude","")])
  unless (fstV r == N 2 && map (fst . row) (fromListV (sndV r)) == [80,tag])
    (fail ("expected " ++ show tag ++ " for " ++ src ++ ", got " ++ diagnostic r))

numbers :: Integer -> Integer -> Val
numbers a b = pairV (N (fromInteger a)) (N (fromInteger b))

factorial, loop :: String
factorial = "step ((n,_),_) = (f n,0); f n decreasing n; f 0 = 1; f n = n * f (n-1)"
loop = "step (_, (s,i)) = (s,loop i); loop x = loop x"

-- Only the linker may open the program for writing. If this process did,
-- a check starting another program at that moment would pass the open
-- descriptor to its child and the system would refuse to run the file.
programFile :: (FilePath -> IO a) -> IO a
programFile use = withTempDir (use . (</> "program"))

linked :: ElfInput -> [ElfInput] -> (([String] -> String -> IO (ExitCode,String,String)) -> IO ()) -> IO ()
linked entry bodies test = when (arch == "x86_64" && os == "linux") $
  programFile $ \path -> do
    linkObject path (buildElfModule entry bodies) >>= either fail pure
    test (readProcessWithExitCode path)

-- These exercise the same graph decoder and hashing code for the embedded
-- compiler and the rebuilt native compiler. No source text reaches the decoder.
graphChecks :: Runner -> IO ()
graphChecks run = do
  let graph src imports = do
        reply <- run (requestFiles (N 16) "Root" (("Root",src):imports) [("Prelude","")])
        unless (isZero (fstV reply)) (fail (diagnostic reply))
        either fail pure (decodeGraph reply)
      node ds n = case [d | d <- ds, definitionName d == n] of
        [d] -> pure d
        _ -> fail ("missing or duplicate graph node " ++ n)
      ids ds = mapM (fmap definitionId . node ds)
      same a b = unless (a == b) (fail "definition changed under renaming")
      different a b = when (a == b) (fail "definition edit went unnoticed")
      client f = unlines ["import Lib","twice x = " ++ f ++ " (" ++ f ++ " x)",
                          "testIt = twice 1 == 3","other x = x + 1"]
      imported f k = graph (client f) [("Lib",f ++ " n = n + " ++ show (k :: Int))]
  a <- imported "inc" 1
  b <- imported "next" 1
  c <- imported "inc" 2
  let roots = ["twice","testIt","other"]
  old <- ids a roots
  ids b roots >>= same old
  new <- ids c roots
  zipWithM_ different (take 2 old) new
  same (drop 2 old) (drop 2 new)
  inc <- node a "@Lib.inc"
  other <- node a "other"
  same (definitionId inc) (definitionId other)
  twice <- node a "twice"
  same (dependencies twice) [("@Lib.inc",definitionId inc)]
  -- Local occurrences are lexical slots, even under shadowing.
  locals <- graph (unlines
    ["f a = let k b = (a,b) in k a"
    ,"g x = let h y = (x,y) in h x"
    ,"h x = let k x = (x,x) in k x"
    ,"i x = x + 1","j :: Nat -> Nat","j y = y + 1"]) []
  [f,g,h,i,j] <- ids locals ["f","g","h","i","j"]
  same f g
  different f h
  same i j
  let parity n m k = unlines [n ++ " [] = " ++ k,n ++ " (_:xs) = " ++ m ++ " xs"]
      evenPart = parity "even" "odd" "1"
  pairs <- graph (evenPart ++ parity "odd" "even" "0") []
  renamed <- graph (parity "a" "z" "0" ++ parity "z" "a" "1") []
  edited <- graph (evenPart ++ parity "odd" "even" "2") []
  pairIds@[evenId,oddId] <- ids pairs ["even","odd"]
  different evenId oddId
  ids renamed ["z","a"] >>= same pairIds
  ids edited ["even","odd"] >>= zipWithM_ different pairIds
  -- With no distinguishing labels either root gives the same traversal.
  symmetric <- graph (evenPart ++ parity "odd" "even" "1") []
  [left,right] <- ids symmetric ["even","odd"]
  same left right
  let choices patternName = graph (unlines
        ["data Choice = This | That",
         "select x = case x of " ++ patternName ++ " -> 0; _ -> 1"]) []
  this <- choices "This"
  that <- choices "That"
  [one,two] <- mapM (fmap definitionId . flip node "select") [this,that]
  different one two
  let dictionary op = graph (unlines
        ["interface Op a where","  use :: a -> a",
         "implementation choice :: Op Nat where","  use x = x " ++ op ++ " 1",
         "value = use choice 2"]) []
  add <- dictionary "+"
  sub <- dictionary "-"
  [v,w] <- mapM (fmap definitionId . flip node "value") [add,sub]
  different v w
  putStrLn "Definition graph identities and dependencies passed"

-- The first vectors also cover padding into a second block.
hashChecks :: IO ()
hashChecks = do
  let sha = concatMap (\b -> let s = showHex b "" in replicate (2 - length s) '0' ++ s) . BS.unpack . sha256 . BC.pack
  forM_ [("","e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
         ("abc","ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
         (replicate 56 'a',"b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a")] $ \(s,expected) ->
    unless (sha s == expected) (fail ("SHA-256 of " ++ show s ++ " is " ++ sha s))

-- Compare a prepared input with direct execution on all four boundary slots, including changes
-- to the state size after a shared recursive call and an input branch.
preparedChecks :: IO ()
preparedChecks = do
  program <- loadClient
    [ "step ((a,b),(s,i)) ="
    , "  let x = if b == 0 then 0 else count (forest i)"
    , "  in (i, (x + b, if a == 0 then x else a + count (forest s)))"
    , "count [] = 0"
    , "count (_:xs) = 1 + count xs" ]
  let bytes = snapshot program
      direct = runImage bytes
      samples = [zeroV,N 3,pairV (N 4) (N 1)]
  forM_ samples $ \input -> do
    let prepared = prepareInput bytes input
    forM_ samples $ \state ->
      unless (prepared state == direct (boundary state input)) (fail "prepared boundary mismatch")

-- Exercise the query protocol with the embedded compiler or a rebuilt
-- executable. Use an empty Prelude so every declaration is explicit.
nestedCount :: String
nestedCount = unlines
  [ "items _ [] = []", "items n (_:xs) = n : items n xs"
  , "size [] = 0", "size (_:xs) = 1 + size xs"
  , "total _ [] = 0", "total n (PackFix x:xs) = size (items n x) + total n xs"
  , "step ((_,n),(s,PackFix i)) = (s,total n i)" ]

queryChecks :: Runner -> IO ()
queryChecks run = do
  hashChecks
  preparedChecks
  -- Within one section all inference precedes verification. Across
  -- sections a dependency's failed proof precedes the client's error.
  let invalid = ("Laws","law invalid = False")
      broken = ("Bad","x = 1 + True")
      client = ("Root","import Laws\nimport Bad\ny = 1 + True")
      first local shipped name tag = do
        reply <- run (checkBundle "Root" (client:local) (("Prelude",""):shipped))
        case map row (fromListV (sndV reply)) of
          [(80,owner),(k,_)] | fstV reply == N 2 && decodeText owner == name && k == tag -> pure ()
          _ -> fail ("unexpected module diagnostic " ++ diagnostic reply)
  first [invalid,broken] [] "Bad" 60
  first [broken] [invalid] "Laws" 99
  first [invalid,("Bad","x = 1")] [] "Laws" 99
  let ask k source = run (requestFiles (N k) "Root" [("Root",source)] [("Prelude","")])
      rows k source = do
        reply <- ask k source
        unless (not (isZero reply) && isZero (fstV reply)) (fail (diagnostic reply))
        pure (map row (fromListV (sndV reply)))
      expect k source tag = do
        r <- ask k source
        unless (fstV r == N 2 && map (fst . row) (fromListV (sndV r)) == [80,tag])
          (fail (show (k,source,tag,diagnostic r)))
      library = "wire Input = Nat\nwire Output = List Nat\n"
      program = library ++ "step (_, (s,i)) = (s,i)\n"
  -- Each definition doubles the work of specialization. A comment in an
  -- unused file used to buy enough fuel to change a limit into success.
  -- Counting loaded tokens still let an unused function do the same.
  let expanded depth = unlines $
        "f0 x = x + 1" :
        [ "f" ++ show i ++ " x = " ++ f ++ " (" ++ f ++ " x)"
        | i <- [1..depth], let f = "f" ++ show (i-1) ] ++
        ["testGood = f" ++ show depth ++ " 0 == " ++ show (2^depth :: Int)]
      unused = ("Unused","-- " ++ replicate 8192 'x')
      ignored = "ignored x = \"" ++ replicate 1100 'x' ++ "\"\n"
  forM_ [(3,12::Int),(10,8)] $ \(mode,depth) -> do
    let source = expanded depth
    alone <- ask mode source
    padded <- run (requestFiles (N mode) "Root" [("Root",source),unused] [("Prelude","")])
    extended <- ask mode (source ++ ignored)
    unless (fstV alone == N 0 && alone == padded && alone == extended)
      (fail ("expected the same successful compilation in mode " ++ show mode))
  -- Running out of a budget is an error in a valid program. It names the
  -- module, the position, the definition and the budget.
  let doubled = init (lines (expanded (19 :: Int)))
      d i = "d" ++ show (i :: Int)
      entry = "step (_, (s,i)) = (s,i)"
      runsOut files why = do
        reply <- run (checkBundle "Root" files [("Prelude","")])
        unless (fstV reply == N 2 && diagnostic reply == why)
          (fail ("expected " ++ why ++ ", got " ++ diagnostic reply))
  runsOut [("Root",unlines (doubled ++ ["walk [] = 0","walk (x:xs) = f19 x + walk xs",
      "step (_, (s,i)) = (s,walk [1,2])"]))]
    "Root:23:22 (45) specialization ran out of work @Root.walk"
  runsOut [("Root",unlines (doubled ++ ["step (_, (s,i)) = (s,f19 1)"]))]
    "Root:21:1 (45) specialization ran out of work step"
  runsOut [("Root",unlines ["import Lib",entry]),("Lib",unlines (doubled ++ ["law same x = f19 x == f19 x"]))]
    "Lib:21:5 (45) specialization ran out of work same"
  runsOut [("Root",unlines ["import Lib",entry]),
           ("Lib",unlines ("d0 x = (x,x)" : [d i ++ " x = " ++ d (i-1) ++ " (" ++ d (i-1) ++ " x)" | i <- [1..4]]))]
    "Lib:4:1 (44) type inference ran out of work d3"
  let bug = listV [entryRow 80 (N 0) "Root",entryRow 49 (N 3) "Pass.site"]
      entryRow k at name = pairV at (pairV at (pairV (N k) (listV [N (fromIntegral (fromEnum c)) | c <- name])))
  unless ("Root:3:3 (49) internal compiler error" `isPrefixOf` diagnostic (pairV (N 4) bug))
    (fail (diagnostic (pairV (N 4) bug)))
  portable <- rows 9 program
  schema <- rows 12 program
  terminal <- rows 14 program
  unless (map fst schema == [115,116] && any ((==109) . fst) portable &&
          terminal == schema ++ [(121,zeroV)] ++ portable) (fail "inconsistent portable output")
  decisions <- rows 18 (unlines
    ["walk (PackFix []) = 0","walk (PackFix (x:xs)) = 1 + walk x + walk (PackFix xs)",
     "step ((_,n),(s,i)) = (s,walk (if n == 0 then s else i))"])
  unless (decisions == [(123,listV [N 0]),(130,listV [N 8]),(122,listV (map N [0,1,1,1,1]))])
    (fail "missing selected tree optimization")
  nested <- rows 18 nestedCount
  unless (any (\(tag,v) -> tag == 124 && map spineLen (drop 1 (fromListV v)) == [0,3,1]) nested)
    (fail ("missing nested map elimination " ++ show nested))
  fused <- rows 18 (unlines
    ["items _ [] = []", "items n (x:xs) = (n+x) : items n xs",
     "reduce a [] = a", "reduce a (x:xs) = reduce (a+x) xs",
     "step ((_,n),(s,_)) = (s,(reduce 0 (items n [1,2]),reduce 1 (items n [2,3])))"])
  unless (length (filter ((==125) . fst) fused) == 1 &&
          [spineLen (fstV v) | (122,v) <- fused] == [0,0])
    (fail ("expected one shared fused loop " ++ show fused))
  grouped <- rows 18 (unlines
    ["run a [] = a", "run a (x:xs) = run (a+x) xs",
     "step ((_,n),(s,_)) =", "  let ys = [n,2]",
     "  in (s,(run 1 ys,run 2 ys,run 3 ys,run 4 ys))"])
  unless ([length (fromListV v) | (125,v) <- grouped] == [3])
    (fail ("expected a single loop recording four folds " ++ show grouped))
  let exits result = rows 18 (unlines
        ["run a [] = a", "run a (x:xs) = run (a+x) xs",
         "step ((_,n),(s,_)) =", "  let ys = [n,2]", "      zs = [n,3]",
         "      a = run 1 ys", "      b = run 2 zs",
         "      c = run 3 ys", "      d = run 4 zs", "  in (s," ++ result ++ ")"])
      loops = length . filter ((==125) . fst)
  tuples <- exits "((a,c),(b,d))"
  arithmetic <- exits "(a+c,b*d)"
  unless (loops tuples == 1 && loops arithmetic == 2)
    (fail ("unexpected reuse of grouped loop exits " ++ show (tuples,arithmetic)))
  let variants update result = do
        report <- rows 18 (unlines
          ["stats 0 = (0,1)", "stats n = let p = stats (n-1) in (" ++ update ++ ",snd p+1)",
           "step ((_,n),(s,_)) = (s," ++ result ++ ")"])
        pure [v | (128,v) <- report]
  layouts <- variants "fst p+1" "(fst (stats n),fst (stats (n+1)),snd (stats n))"
  coupled <- variants "fst p+snd p" "fst (stats n)"
  escaped <- variants "fst p+1" "let p = stats n in (fst p,p)"
  large <- variants ("fst p" ++ concat (replicate 65 "+n")) "fst (stats n)"
  unless (length large == 1) (fail "refused to select a field of a large routine")
  unless (length layouts == 2 && head layouts /= last layouts && null coupled && null escaped)
    (fail ("unexpected result variants " ++ show (layouts,coupled,escaped)))
  let forwarded result = do
        report <- rows 18 (unlines
          ["stats 0 = (0,1)", "stats n = let p = stats (n-1) in (fst p+1,snd p+1)",
           "wrap 0 n = stats n", "wrap k n = wrap (k-1) n",
           "outer 0 n = wrap 1 n", "outer k n = outer (k-1) n",
           "bad 0 = (0,1)", "bad n = let p = bad (n-1) in (fst p+snd p,snd p+1)",
           "step ((_,n),(s,_)) = (s," ++ result ++ ")"])
        pure [v | (128,v) <- report]
  chain <- forwarded "(fst (outer 2 n),fst (wrap 1 n),fst (stats n))"
  -- Only one arm can do without the second field. The other projects.
  mixed <- forwarded "fst (if n < 3 then outer 2 n else bad n)"
  unless (length chain == 3 && length mixed == 3)
    (fail ("expected shared dependencies and one narrow arm " ++ show (chain,mixed)))
  -- Neither caller depends on the other, so both make what they need.
  peers <- rows 18 (unlines
    ["stats 0 = (0,1)", "stats n = let p = stats (n-1) in (fst p+1,snd p+1)",
     "items _ [] = []", "items n (x:xs) = (n+x) : items n xs",
     "reduce a [] = a", "reduce a (x:xs) = reduce (a+x) xs",
     "left 0 n = fst (stats n) + reduce 0 (items n [n,2])", "left k n = left (k-1) (n+1)",
     "right 0 n = fst (stats n) * reduce 1 (items n [n,3])", "right k n = right (k-1) (n+2)",
     "step ((_,n),(s,_)) = (s,(left 2 n,right 3 n))"])
  unless ([length [() | (t,_) <- peers, t == tag] | tag <- [125,128]] == [1,1])
    (fail ("expected independent callers to share generated routines " ++ show peers))
  let argumentSlots update = do
        report <- rows 18 (unlines
          ["use 0 p q = fst p + snd q", "use k p q = use (k-1) " ++ update,
           "step ((_,n),(s,_)) = (s,use 1 (n,2) (3,n))"])
        pure [map spineLen (fromListV v) | (129,v) <- report]
  stableSlots <- argumentSlots "p q"
  swappedSlots <- argumentSlots "q p"
  unless (stableSlots == [[1,2]] && null swappedSlots)
    (fail ("unexpected recursive argument layouts " ++ show (stableSlots,swappedSlots)))
  let joint result = do
        report <- rows 18 (unlines
          ["stats 0 = (1,1)", "stats n = let p = stats (n-1) in (fst p+1,snd p+1)",
           "use 0 p = fst p", "use k p = use (k-1) p",
           "change 0 p = (fst p+2,snd p+1)", "change k p = change (k-1) p",
           "step ((_,n),(s,_)) = (s," ++ result ++ ")"])
        pure (length [() | (128,_) <- report], length [() | (129,_) <- report])
  viaCall <- joint "use 2 (stats n)"
  sameLayout <- joint "(fst (stats n),use 1 (stats (n+1)))"
  adaptedLayout <- joint "(fst (change 1 (n,2)),use 2 (change 1 (n+1,3)))"
  whole <- joint "let p = stats n in (use 2 p,p)"
  let chain = iterate (\x -> "change 1 (" ++ x ++ ")") "stats n"
  -- The number of variants doesn't depend on the number of calls.
  deep <- mapM (\k -> joint ("use 2 (" ++ chain !! k ++ ")")) [12,600]
  unless (deep == [(2,2),(2,2)]) (fail ("expected two variants and two narrowed routines " ++ show deep))
  let counts = map fst [viaCall,sameLayout,adaptedLayout,whole]
  unless (counts == [1,1,1,0]) (fail ("unexpected producer variants " ++ show counts))
  -- The size of one routine does not decide whether others are selected.
  let additions = concat (replicate 48 "+1")
  partialBatch <- rows 18 (unlines
    ["use 0 p = fst p", "use k p = use (k-1) p",
     "big 0 p = (fst p" ++ additions ++ ",snd p)", "big k p = big (k-1) p",
     "helper 0 p = (fst p+2,snd p+1)", "helper k p = helper (k-1) p",
     "wrap 0 p = helper 1 p", "wrap k p = wrap (k-1) (fst p" ++ additions ++ ",snd p)",
     "small 0 = (1,1)", "small k = let p = small (k-1) in (fst p+1,snd p+1)",
     "step ((_,n),(s,_)) = (s,(use 2 (big 1 (n,3)),use 2 (wrap 1 (n,3)),use 2 (small n)))"])
  unless (length [() | (128,_) <- partialBatch] == 4 &&
          length [() | (129,_) <- partialBatch] == 4)
    (fail ("expected independent selections " ++ show partialBatch))
  -- One goal can lead to any number of others, and their order is
  -- irrelevant, even if the account runs out. Each selection from `heavy` copies the
  -- whole product, so a hundred of them are too many. The fields of `light`
  -- share nothing and their variants are small.
  let stats = ["fib 0 = 1", "fib 1 = 1", "fib n = fib (n-1) + fib (n-2)",
               "stats 0 = (1,1)", "stats k = let p = stats (k-1) in (fst p+1,snd p+fib k)"]
      balanced _ [x] = x
      balanced op xs = let (a,b) = splitAt (length xs `div` 2) xs
                       in "(" ++ balanced op a ++ op ++ balanced op b ++ ")"
      field k i x | k == (1::Int) = x
                  | i < h = field h i ("fst (" ++ x ++ ")")
                  | otherwise = field (k-h) (i-h) ("snd (" ++ x ++ ")")
        where h = k `div` 2
      orders functions others = forM [others ++ ["fst (stats n)"],"fst (stats n)" : others] $ \xs -> do
        report <- rows 18 (unlines (stats ++ functions ++ ["step ((_,n),(s,_)) = (s," ++ balanced "+" xs ++ ")"]))
        pure (length [() | (128,_) <- report])
      count = show :: Int -> String
      record k shared = ["conf 0 n = let c = n" ++ concat ["*(n+" ++ count i ++ ")" | i <- [1..shared]] ++
                           " in " ++ balanced "," ["(c+" ++ count i ++ ")" | i <- [1..k]],
                         "conf k n = conf (k-1) (n+1)"]
      fields k = [field k i "conf 1 n" | i <- [0..k-1]]
  separate <- orders (concat [["f" ++ count i ++ " 0 x = (x+" ++ count i ++ ",x+1)",
                               "f" ++ count i ++ " k x = f" ++ count i ++ " (k-1) x"] | i <- [1..1100]])
                     ["fst (f" ++ count i ++ " 1 n)" | i <- [1..1100]]
  light <- orders (record 150 0) (fields 150)
  heavy <- orders (record 100 350) (fields 100)
  unless ([separate,light,heavy] == [[1101,1101],[151,151],[1,1]])
    (fail ("selection depends on the order " ++ show (separate,light,heavy)))
  linked <- rows 18 (unlines
    (["f0 0 x = (x+2,x+1)", "f0 k x = f0 (k-1) x"] ++
     concat [["f" ++ count i ++ " 0 x = f" ++ count (i-1) ++ " 1 x",
              "f" ++ count i ++ " k x = f" ++ count i ++ " (k-1) x"] | i <- [1..1099]] ++
     ["step ((_,n),(s,_)) = (s,fst (f1099 1 n))"]))
  unless (length [() | (128,_) <- linked] == 1100) (fail "gave up on a long chain of goals")
  kept <- rows 18 (unlines
    ["fib 0 = 1", "fib 1 = 1", "fib n = fib (n-1) + fib (n-2)",
     "items [] = []", "items (x:xs) = fib x : items xs",
     "reduce a [] = a", "reduce a (x:xs) = reduce (a+x) xs",
     "step (_, (s,_)) = (s,reduce 0 (items [3,4]))"])
  unless (any ((==126) . fst) kept && all ((/=125) . fst) kept)
    (fail ("expected parallel map before fold " ++ show kept))
  -- The native reply includes code, relocations and root maps. A
  -- repeated expression should compile exactly like an explicit alias.
  let sums result = rows 4 ("step ((s,n),_) = let a = s+n in (a," ++ result ++ ")")
  alias <- sums "a"
  repeated <- sums "s+n"
  different <- sums "s*n"
  unless (repeated == alias && different /= alias) (fail "local value numbering")
  api <- rows 11 "export (shown)\nshown x = x\nhidden x = x"
  unless (map fst api == [111]) (fail "private term in interface")
  markers <- ask 11 "answer = 42\nidentity x = x\nstep (_, (s,i)) = (s,i)"
  unless (map fstV (fromListV (sndV markers)) == [N 0,N 1,N 0])
    (fail "only inferred functions without a promise should be marked")
  let suite = "export (shown)\nshown = 1\ntest_private = True\ntestNext = False"
      input = requestFiles (N 17) "Root" [("Root",suite)] [("Prelude","")]
      prepared = prepareInput compilerImage input
      batch names = do
        let state = selectedTests names
            result = prepared state
        unless (result == runImage compilerImage (boundary state input) && isZero (fstV result))
          (fail "prepared test request differs from direct execution")
        pure (sndV result)
  tests <- rows 10 suite
  unless ([decodeText n | (110,n) <- tests] == ["test_private","testNext"] &&
          length [() | (109,_) <- tests] == 2) (fail "test selection")
  plan <- rows 17 suite
  manifest <- batch []
  unless (map row (fromListV (sndV manifest)) == plan &&
          [decodeText n | (110,n) <- plan] == ["test_private","testNext"] &&
          all ((`elem` [110,123,124,125]) . fst) plan)
    (fail "invalid test manifest")
  both <- batch ["testNext","test_private"]
  unless (map row (fromListV (sndV both)) == tests) (fail "selection changed declaration order")
  selected <- batch ["testNext"]
  unless (isZero (fstV selected) &&
          map row (fromListV (sndV selected)) == dropWhile (\(tag,n) -> tag /= 110 || decodeText n /= "testNext") tests)
    (fail "selected test code differs from full compilation")
  forM_ [["shown"],["testNext","testNext"]] $ \names -> do
    invalid <- batch names
    unless (fstV invalid == N 2) (fail "invalid test selection accepted")
  forM_ [10,17] $ \k -> do
    expect k "testBad = 1" 81
    expect k "testGood = True\nlaw wrong = False" 99
    expect k "testGuard requires False\ntestGuard = True" 97
    expect k "testGood = assert (\\_ -> False) True" 96
  -- Unfold a known pair once. Unknown children are independent, even
  -- when their spine lengths agree or a second function visits them.
  let pairLaw rhs = unlines
        [ "visit (PackFix []) = 0"
        , "visit (PackFix (x:xs)) = 1 + 2*visit x + visit (PackFix xs)"
        , "other (PackFix []) = 1"
        , "other (PackFix (x:xs)) = 1 + 2*other x + other (PackFix xs)"
        , "law pair x xs = visit (PackFix (x:xs)) === " ++ rhs
        , "step (_, (s,i)) = (s,visit i)" ]
  _ <- rows 9 (pairLaw "1 + 2*visit x + visit (PackFix xs)")
  forM_ [ "1 + 2*visit (PackFix xs) + visit x"
        , "1 + 2*visit x + visit x"
        , "1 + 2*other x + visit (PackFix xs)"
        , "2 + 2*visit x + visit (PackFix xs)" ] $ \rhs ->
    expect 9 (pairLaw rhs) 99
  -- Substitution exposes a literal to a projection that originally
  -- read a formal. The tail of numeral two is still nonempty.
  let literalLaw n = unlines
        [ "has (PackFix []) = False"
        , "has (PackFix (_:_)) = True"
        , "visit (PackFix []) = 0"
        , "visit (PackFix (_:xs)) = if has (PackFix xs) then 1 + visit (PackFix xs) else 1"
        , "law singleton = visit (natTree " ++ n ++ ") === 1"
        , "step (_, (s,i)) = (s,visit i)" ]
  _ <- rows 9 (literalLaw "1")
  expect 9 (literalLaw "2") 99
  _ <- rows 9 $ unlines
    [ "first (PackFix (x:_)) = x"
    , "first _ = PackFix []"
    , "rest (PackFix (_:xs)) = PackFix xs"
    , "rest _ = PackFix []"
    , "law twice i = first (rest i) === first (rest i)"
    , "step (_, (s,i)) = (s,i)" ]
  let genericLaw l r = unlines
        [ "foldTree leaf node (PackFix []) = leaf"
        , "foldTree leaf node (PackFix (x:xs)) = node (foldTree leaf node x) (foldTree leaf node (PackFix xs))"
        , "law pair leaf node x xs = foldTree leaf node (PackFix (x:xs)) ==="
        , "  node (foldTree leaf node " ++ l ++ ") (foldTree leaf node " ++ r ++ ")"
        , "step (_, (s,i)) = (s,i)" ]
  _ <- rows 9 (genericLaw "x" "(PackFix xs)")
  expect 9 (genericLaw "(PackFix xs)" "x") 99
  -- Nested matches test the tail before the outer guard has established
  -- nonemptiness. Repeating the match must agree on both paths.
  let parseLaw rhs fallback = unlines
        [ "parse (PackFix [x,y]) = (x,y)"
        , "parse _ = (PackFix [],PackFix [])"
        , "again (PackFix [x,y]) = " ++ rhs
        , "again _ = " ++ fallback
        , "law repeated i = parse i === again i"
        , "step (_, (s,i)) = (s,parse i)" ]
      blank = "(PackFix [],PackFix [])"
  _ <- rows 9 (parseLaw "(x,y)" blank)
  expect 9 (parseLaw "(y,x)" blank) 99
  expect 9 (parseLaw "(x,y)" "(natTree 1,PackFix [])") 99
  -- The exact match and the open prefix have different complements.
  -- Neither test needs to split on every possible missing link.
  let width = 12 :: Int
      exact = "[" ++ intercalate "," (replicate width "_") ++ "]"
      prefix = "(" ++ concat (replicate width "_:") ++ "_)"
      shapeLaw pat cond = unlines
        [ "tag (PackFix " ++ pat ++ ") = 1"
        , "tag _ = 0"
        , "law bound i = tag i == (if " ++ cond ++ " then 1 else 0)"
        , "step (_, (s,i)) = (s,tag i)" ]
  _ <- rows 9 (shapeLaw exact "spine i == 12")
  _ <- rows 9 (shapeLaw prefix "11 < spine i")
  expect 9 (shapeLaw exact "11 < spine i") 99
  expect 9 (shapeLaw prefix "spine i == 12") 99
  let fields = "[x," ++ concat (replicate (width-2) "_,") ++ "y]"
      ends result = unlines
        [ "pick (PackFix " ++ fields ++ ") = (x,y)"
        , "pick _ = " ++ blank
        , "other (PackFix " ++ fields ++ ") = " ++ result
        , "other _ = " ++ blank
        , "law repeated i = pick i === other i"
        , "step (_, (s,i)) = (s,pick i)" ]
  _ <- rows 9 (ends "(x,y)")
  expect 9 (ends "(y,x)") 99
  let tailLaw condition result = unlines
        [ "law bound n = let t = n-1 in if " ++ condition ++ " then " ++ result ++ " else True"
        , "step (_, (s,i)) = (s,i)" ]
  _ <- rows 9 (tailLaw "0 < n" "t < n")
  _ <- rows 9 (tailLaw "0 < t" "1 < n")
  expect 9 (tailLaw "0 < t" "2 < n") 99
  expect 9 (tailLaw "t == 0" "n == 0") 99
  warnings <- rows 13 "f x = (\\x -> x) x"
  unless ([decodeText n | (119,n) <- warnings] == ["x"]) (fail "missing shadow warning")
  -- A pattern hides a definition whichever of the two is checked first.
  forM_ ["alpha","zeta"] $ \n -> do
    hidden <- rows 13 (unlines ["middle " ++ n ++ " = " ++ n ++ " + 1",n ++ " = 3"])
    unless ([decodeText x | (119,x) <- hidden] == [n]) (fail ("shadow warning depends on order: " ++ n))
  let outcome local shipped = do
        reply <- run (checkBundle "Root" local shipped)
        pure (if isZero (fstV reply) then Nothing
              else Just (fst (row (last (fromListV (sndV reply))))))
      modules label local shipped wanted = do
        found <- outcome local shipped
        unless (found == wanted) (fail (label ++ ": " ++ show found))
  -- An interface fixes the helpers of its laws where it is declared. An
  -- implementation cannot supply another id that hides a wrong map.
  let functor = unlines
        [ "id x = x", "compose f g x = f (g x)", "interface Functor f where"
        , "  fmap :: (a -> b) -> f a -> f b", "  law identity xs = fmap id xs === xs"
        , "  law composition p q xs = fmap q (fmap p xs) === fmap (compose q p) xs" ]
      shadowed = ["id :: Unit -> Unit","id x = x"
                 ,"compose :: (Unit -> Unit) -> (Unit -> Unit) -> Unit -> Unit","compose f g x = f (g x)"]
      pairMap body = unlines (shadowed ++ ["data P a = P a a","implementation both :: Functor P where"
                                          ,"  fmap f (P x y) = " ++ body])
      ownHelper = unlines ["id x = x","interface Mapper f where","  over :: (a -> b) -> f a -> f b"
                          ,"  law identity xs = over id xs === xs"]
  modules "swapping map" [("Root",pairMap "P (f y) (f x)")] [("Prelude",functor)] (Just 99)
  modules "lawful map" [("Root",pairMap "P (f x) (f y)")] [("Prelude",functor)] Nothing
  modules "unknown identity" [("Root",ownHelper)] [("Prelude",functor)] (Just 68)
  -- A client sees no more of a type through a second module.
  let box = ("Box","export (Box, mk, unbox)\ndata Box = Box Nat\nmk x = Box x\nunbox (Box x) = x")
      wrapper = ("Wrap","export (make, open)\nimport Box\nmake x = mk x\nopen b = unbox b")
      leak = "law leak x = open (make x) == x"
  modules "leak through a wrapper" [box,wrapper,("Root","import Wrap\n" ++ leak)] [("Prelude","")] (Just 99)
  modules "leak with the name in scope" [box,wrapper,("Root","import Wrap\nimport Box\n" ++ leak)]
    [("Prelude","")] (Just 99)
  -- A shipped module keeps its own imports. A program can use both files.
  let table n = "size _ = " ++ show (n :: Int)
      set = ("Set","import Map\nlaw own x = size x == 1\ncount x = size x")
  modules "sibling of a shipped import" [("Map",table 2),("Root","import Set\nlaw a = count 0 == 1")]
    [("Prelude",""),("Map",table 1),set] Nothing
  modules "both files" [("Map",table 2),("Root","import Set\nimport Map\nlaw a = count 0 + size 0 == 3")]
    [("Prelude",""),("Map",table 1),set] Nothing
  -- Reject a match by a missing case. The rows that fail before it must
  -- not multiply the work, and the facts in scope can exclude the case.
  let letters = "data D = A | B | C | E | F"
      sparse = [letters,"f :: D -> D -> D -> D -> Nat","f a b c d = case (a,b,c,d) of"
               ,"  (A,_,B,_) -> 0","  (_,B,C,_) -> 1","  (C,_,A,E) -> 2","  (_,E,E,_) -> 3"
               ,"  (F,F,_,A) -> 4","  (_,A,_,C) -> 5"]
      upTo n = ["g :: Nat -> Nat","g n = if n < " ++ show (n :: Int) ++ " then (case n of"
               ,"  0 -> 7","  1 -> 8","  2 -> 9) else 1"]
      tagged field = [letters ++ " Nat Nat","isF (F _ _) = True","isF _ = False","h :: D -> Nat"
                     ,"h x = if isF x then (case x of " ++ field ++ ") else 0"]
      clauses = ["data T = A | B | C | D | E | F | G | H | I | J"
                ,"f (A,_,_,_) = 1","f (_,B,_,_) = 2","f (_,_,C,_) = 3","f (_,_,_,D) = 4"
                ,"f (E,F,_,_) = 5","f (_,_,G,H) = 6","f _ = 7","testLast = f (J,J,J,J) == 7"]
      match wanted source = modules (unlines source) [("Root",unlines source)] [("Prelude","")] wanted
  match (Just 92) sparse
  match Nothing (sparse ++ ["  _ -> 6"])
  match Nothing (upTo 3)
  match (Just 92) (upTo 4)
  match Nothing (tagged "F a _ -> a")
  match (Just 92) (tagged "E -> 1")
  match Nothing clauses
  -- A precondition can exclude the case that the clauses leave out.
  let below n = ["small :: Nat -> Nat","small n requires n < " ++ show (n :: Int)
                ,"small 0 = 5","small 1 = 6","testOne = small 1 == 6"]
  match Nothing (below 2)
  match (Just 92) (below 3)
  -- Each clause must not add a case to the proof.
  let digits n = ["digit :: Nat -> Nat","digit n requires n < " ++ show (n :: Int)]
        ++ ["digit " ++ show i ++ " = " ++ show (i+1) | i <- [0 .. 39 :: Int]] ++ ["testOne = digit 39 == 40"]
  match Nothing (digits 40)
  match (Just 92) (digits 41)
  -- One use of a parameter can ask for a positive number and another one
  -- for any number. Then check the first use on each call.
  let gcdStep = "f a b = let u = a % b in if u == 0 then b else a"
      headOf = "first (x:_) = x\nf a xs = if a <= first xs then xs else a : xs"
      positive = "first :: NonEmpty a -> a"
  match Nothing [gcdStep,"testGood = f 7 2 == 7"]
  match (Just 93) [gcdStep,"testBad = f 7 0 == 7"]
  match Nothing [positive,headOf,"test a = nonempty (f a [1])"]
  match (Just 94) [positive,headOf,"testBad = nonempty (f 1 [])"]
  -- Compute a closed claim, including every obligation on the way.
  let sums = ["sum [] = 0","sum (x:xs) = x + sum xs"]
  match Nothing ["law remainder = 7 % 2 == 1"]
  match (Just 99) ["law remainder = 7 % 2 == 2"]
  match Nothing (sums ++ ["law total = sum [1,2,3] == 6","six = assert (\\n -> n == 6) (sum [1,2,3])"])
  match (Just 99) (sums ++ ["law total = sum [1,2,3] == 7"])
  match (Just 96) (sums ++ ["seven = assert (\\n -> n == 7) (sum [1,2,3])"])
  match (Just 90) ["up 0 = 1","up n = up (n+1)","law stops = up 1 == 1"]
  -- The first error by position counts, even if a definition that depends
  -- on fewer others fails too.
  let failing = unlines ["helper = 1","zz = helper + True","user = missing",
        "step ((s,n),_) = (s,user + zz)"]
  forM_ [10,17] $ \k -> expect k failing 60
  lib <- rows 15 library
  native <- rows 15 program
  unless (map fst lib == [115,116] && take 4 (map fst native) == [115,116,121,10])
    (fail "inconsistent C bindings")
  expect 10 "test = True" 82
  expect 12 "wire Output = Nat" 83
  forM_ [3,9,10,11,12,13,14,15,16,17] $ \k -> expect k (library ++ loop) 90
  graphChecks run
  putStrLn "Portable, test, interface, warning and schema requests passed"

nativeChecks :: Runner -> Checks ()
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
  check "malformed replies" $ do
    unless (all (isLeft . decode)
      [zeroV, bad [512] [], bad [256+195] [1,0], bad call [1,6],
       bad call [1,0,1,0], bad (256:call) [1,0], mapped 1 0, mapped 0 512])
      (fail "accepted malformed native code")
    table :| _ <- either fail pure (decode (mapped 0 258))
    unless (elfBitmap table == [2,1]) (fail "wrong slot order in native root map")
  check "verification before native code" $ do
    rejected <- run (request loop)
    unless (fstV rejected == N 2) (fail "native build bypassed verification")
  -- Sixteen independent choices exceed the old 524288-step walk.
  -- Only the last path, with every argument nonzero, violates r > 0.
  check "independent proof paths" $ do
    let args = ["a" ++ show i | i <- [1..16 :: Int]]
        name = unwords ("gap":args)
        term x = "(if " ++ x ++ " == 0 then 1 else 0)"
        gap claim = unlines
          [ name ++ " ensures \\r -> r " ++ claim
          , name ++ " = " ++ intercalate " + " (map term args)
          , "step (_, (s,i)) = (s,i)" ]
    _ <- run (request (gap "<= 16")) >>= either fail pure . decode
    reject run 98 (gap "> 0")
  -- Every arm divides by a computed value and needs its own proof. Check
  -- them once instead of following each of the 2^16 combinations.
  check "independent checked arms" $ do
    let arms = [1..16] :: [Natural]
        arm k = "(if s % " ++ show (k+2) ++ " == n % " ++ show (k+3) ++ " then n % (n+" ++ show k ++ ") else 1)"
        total n = sum [if 2 `mod` (k+2) == n `mod` (k+3) then n `mod` (n+k) else 1 | k <- arms]
        inputs = [0,5,41] :: [Natural]
    reply <- run (request ("step ((s,n),_) = (s," ++ intercalate " + " (map arm arms) ++ ")"))
    entry :| bodies <- either fail pure (decode reply)
    linked entry bodies $ \execute -> do
      result <- execute ["--state","2"] (unlines (map show inputs))
      unless (result == (ExitSuccess,unlines (map (show . total) inputs),""))
        (fail ("independent checked arms: " ++ show result))
  -- Following every combination of these choices would take 2^24 walks.
  -- Invalid programs have to be rejected just as directly.
  check "splitting only relevant choices" $ do
    let arms = [1..24 :: Int]
        choice yes k = "(if m % " ++ show (k+2) ++ " == n % " ++ show (k+3) ++ " then " ++ yes ++ " % (n+" ++ show k ++ ") else 1)"
        total yes = intercalate " + " (map (choice yes) arms)
        accept src = run (request (unlines src)) >>= either fail (const (pure ())) . decode
        -- One check needs an earlier choice among many others.
        correlated other =
          [ "step ((m,n),_) ="
          , "  let d = if n == 0 then 1 else " ++ other
          , "      t = " ++ total "n"
          , "  in (m,if n == 0 then t else t % d)" ]
        -- Every arm has a check and a recursive call.
        recursive next =
          [ "f 0 m = m", "f n m = " ++ total ("f " ++ next ++ " m")
          , "step ((m,n),_) = (m,f n m)" ]
        -- A caller relies on the result size of a function with checks.
        sized result =
          [ "g n =", "  let m = n / 2", "      t = " ++ total "n"
          , "  in if t == 3 then " ++ result ++ " else n"
          , "step ((m,n),_) = (m,5 % (1 + g n - n))" ]
    accept (correlated "n")
    reject run 93 (unlines (correlated "n-1"))
    accept (recursive "(n-1)")
    reject run 90 (unlines (recursive "n"))
    accept (sized "n")
    reject run 93 (unlines (sized "n-1"))
  -- Folding every product would store a constant of 2^19 bits here.
  check "repeated squaring of a constant" $ do
    let square i = "      a" ++ show i ++ " = a" ++ show (i-1) ++ " * a" ++ show (i-1)
    _ <- run (request (unlines (["step ((s,n),_) =","  let a0 = 65536 * 65536"]
      ++ map square [1..14 :: Int] ++ ["  in (s,if n == 7 then a14 % 10 else 1)"])))
      >>= either fail pure . decode
    pure ()
  check "size through a final choice" $ do
    let size other = unlines
          [ "size 0 = 0"
          , "size n = let r = size (n-1) in if n == 1 then r+1 else " ++ other
          , "step ((_,n),(s,_)) = (s,assert (\\v -> v == n) (size n))" ]
    _ <- run (request (size "1+r")) >>= either fail pure . decode
    reject run 96 (size "2+r")
  check "calls under collection" $ do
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
    unless ("nl_x64_nodes" `notElem` concatMap (map relSymbol . elfRelocs) (entry:bodies))
      (fail "counted nodes for a numerical rank")
  check "tree equality" $ do
    equality <- run (request "step (_, (s,i)) = (i,same i s)")
    eq :| helpers <- either fail pure (decode equality)
    unless ("nl_x64_nodes" `notElem` concatMap (map relSymbol . elfRelocs) (eq:helpers))
      (fail "structural recursion still evaluates its rank")
    linked eq helpers $ \execute -> do
      let tree = "(((1,2),1),0)\n"
      result <- execute ["--cells","128"] (tree ++ tree ++ "0\n0\n")
      unless (result == (ExitSuccess,"0\n1\n0\n1\n",""))
        (fail ("native tree equality: " ++ show result))
  -- The output formatter borrows the size table for i, which survives
  -- as a child of the next state. Rotate it out and reuse its address.
  check "retained subtree sizes" $ do
    -- A wide numeral can return the cell which the last step had noted as
    -- garbage. A small step must not free it a second time.
    let keepSource = unlines
          [ "grow 0 = emptyTree","grow n = treeCons (natTree (n+5)) (grow (n-1))"
          , "step (_, (s,i)) =","  let k = readNat 0 (firstTree i)"
          , "  in if k == 0 then (s,treeCons s (grow 100)) else (grow k,emptyTree)" ]
        wide = "(0, 100000000000000000000000000)"
    kept :| keptBodies <- run (nativeBundle "Root" [("Root",keepSource)] libraryFiles) >>= either fail pure . decode
    linked kept keptBodies $ \execute ->
      forM_ [["(300,0)",wide,"(400,0)"],["(300,0)",wide,"(400,0)","(0, 5)"]
            ,"(300,0)":replicate 3 wide ++ ["(0, 5)"]] $ \inputs -> do
        serial <- execute ["--jobs","1"] (unlines inputs)
        shared <- execute ["--jobs","2"] (unlines inputs)
        unless (serial == shared && let (code,_,err) = serial in code == ExitSuccess && null err)
          (fail ("wide numeral on an indexed state: " ++ show inputs))
    let rotateSource = "step ((s,_),(old,i)) = (treeCons i (firstTree old),(s,i))"
    rotate <- run (nativeBundle "Root" [("Root",rotateSource)] libraryFiles)
    rotating :| helpers <- either fail pure (decode rotate)
    linked rotating helpers $ \execute -> do
      let inputs = take 24 (cycle [pairV (N k) zeroV | k <- [1,19,2,2^(65::Int),7]])
          states = scanl (\old i -> pairV i (fstV old)) zeroV inputs
          expected = zipWith (\s i -> showVal (pairV (N (nodeCount s)) i)) states inputs
      result <- execute ["--cells","48"] (unlines (map showVal inputs))
      unless (result == (ExitSuccess,unlines expected,""))
        (fail ("native retained subtree sizes: " ++ show result))
  -- Retain both edges of each diamond, then promote one child to the
  -- root. Logical size grows past a machine word in a small arena.
  check "shared commit and rollback" $ do
    let shareSource = unlines
          [ "step ((n,_),(old,i)) = case readNat 0 i of"
          , "  1 -> (treeCons old old,n)"
          , "  2 -> (firstTree old,n)"
          , "  3 -> (emptyTree,n)"
          , "  4 -> (emptyTree,100000)"
          , "  _ -> (i,n)" ]
    share <- run (nativeBundle "Root" [("Root",shareSource)] libraryFiles)
    sharing :| children <- either fail pure (decode share)
    linked sharing children $ \execute -> do
      let seed = showVal (listV (replicate 320 (N 1)))
          inputs = [seed] ++ replicate 70 "1" ++ replicate 70 "2" ++ ["3"]
          sizes = take 71 (iterate (\n -> 2*n+1) (640 :: Integer))
          expected = map show (0 : sizes ++ reverse (init sizes))
          twice xs = unlines (xs ++ xs)
      result <- execute ["--cells","512"] (twice inputs)
      unless (result == (ExitSuccess,twice expected,""))
        (fail ("native shared commit: " ++ show result))
      (status,out,err) <- execute ["--cells","340","--output-bytes","4"]
        (unlines [seed,"1","4","2","3",seed,"3"])
      unless (status /= ExitSuccess && "OutputLimit" `isInfixOf` err &&
              out == "0\n640\n1281\n640\n0\n640\n")
        (fail ("native shared rollback: " ++ show (status,out,err)))
  -- [1] has two logical nodes but only one ordinary cell. Each
  -- duplication doubles both counts and adds one. Inherited storage
  -- includes three boundary cells and the limbs of the logical size.
  let diamonds = "step ((n,_),(s,i)) = (treeCons s s,n)"
      inherited :: Int -> Integer
      inherited k = 2^(k+1) - 1
      other k = 5 + limbs (3 * 2^k - 1)
      reserve k = inherited k + other k
      shared k = k + 1 + other k
      limbs :: Integer -> Integer
      limbs n | n < 2^(63::Int) = 0
              | n < 2^(64::Int) = 1
              | otherwise = 2
      sharedReport name make prefix = check name $ do
        reply <- run (make "Root" [("Root",diamonds)] libraryFiles)
        code :| defs <- either fail pure (decode reply)
        linked code defs $ \predict -> do
          let inputs = unlines (replicate 91 "0")
              line n = prefix ++ show n ++ ", 2)"
              want = unlines [line (reserve k) | k <- [0..90::Int]]
              stream = map (line . shared) [0..90]
              args = ["--state","[1]","--cells","192","--instructions","200"]
          result <- predict args inputs
          unless (result == (ExitSuccess,want,"")) (fail ("shared reserve " ++ show result))
          tight <- predict ("--stream-reserve":args) inputs
          unless (tight == (ExitSuccess,unlines stream,"")) (fail ("stream reserve " ++ show tight))
          -- The printed tree loses sharing. Its first forecast must
          -- budget for all 31 cells even with the stream flag.
          let expanded = iterate (\x -> "(" ++ x ++ "," ++ x ++ ")") "[1]" !! 4
          resumed <- predict ["--state",expanded,"--stream-reserve"] "0\n"
          unless (resumed == (ExitSuccess,line (reserve (4::Int)) ++ "\n",""))
            (fail ("resumed reserve " ++ show resumed))
          -- The two edges to the wide seed charge four limbs. The
          -- committed bound knows they can retain only two. Reject
          -- a report and check that its larger bound never takes effect.
          let large = "[" ++ intercalate "," (replicate 100 "1") ++ "]"
              wide = map line [9..13::Integer]
          (status,out,err) <- predict ["--state","18446744073709551616","--stream-reserve",
                                       "--output-bytes",show (length (last wide))]
            (unlines (replicate 4 "0" ++ [large,"0"]))
          unless (status /= ExitSuccess && "line 5 (OutputLimit)" `isInfixOf` err &&
                  out == unlines wide) (fail ("stream rollback " ++ show (out,err)))
  sharedReport "shared reserve" forecastBundle "(1, 0, "
  sharedReport "shared reserve by span" spanBundle "(1, 1, 0, 0, 2, 0, "
  -- The input selects the output, but only the duplicated state can
  -- survive. The eight list cells count on this dispatch alone.
  forM_ [("peak",forecastBundle,"(1, 0, "),("span",spanBundle,"(1, 1, 0, 0, 2, 0, ")] $
    \(name,make,prefix) -> check ("predicate reserve " ++ name) $ do
      let src = "step (_, (s,i)) = (treeCons s s, if null (forest i) then 0 else 1)"
          inputs = "0\n[1,2,3,4,5,6,7,8]\n0\n0\n"
          reports = unlines [prefix ++ show n ++ ", 2)" | n <- [6,15,8,9 :: Int]]
      code :| defs <- run (make "Root" [("Root",src)] libraryFiles) >>= either fail pure . decode
      linked code defs $ \predict -> do
        result <- predict ["--stream-reserve","--state","[1]"] inputs
        unless (result == (ExitSuccess,reports,"")) (fail (name ++ " predicate reserve " ++ show result))
  -- Measure the actual step independently of both predictors.
  check "measured shared reserve" $ do
    actual <- run (nativeBundle "Root" [("Root",diamonds)] libraryFiles) >>= either fail pure . decode
    let bounds = map shared [0..90]
    checkDispatch actual "[1]" (replicate 91 "0")
      (unlines ["(1, 0, " ++ show n ++ ", 2)" | n <- bounds])
  -- Replace the outer wrapper on each record. Only the duplicated
  -- child survives. The host must also fit the wide logical sizes
  -- of intermediate subtrees while preparing the next boundary.
  check "retained child" $ do
    let wrapped = "step ((n,_),(s,_)) = let t = firstTree s in (treeCons (treeCons t t) emptyTree,n)"
        records = unlines (replicate 91 "0")
        sizes = take 91 (iterate (*2) (3 :: Integer))
        expected = unlines ["(1, 0, " ++ show (8+k+limbs n) ++ ", 3)"
                           | (k,n) <- zip [0..] sizes]
    pair <- run (buildBundle "Root" [("Root",wrapped)] libraryFiles)
    (wrapper :| bodies, budget :| costs) <- either fail pure (decodeBuild pair)
    linked budget costs $ \predict -> do
      result <- predict ["--stream-reserve","--state","[[1]]"] records
      unless (result == (ExitSuccess,expected,"")) (fail ("retained child " ++ show result))
    linked wrapper bodies $ \execute -> do
      result <- execute ["--cells","100","--state","[[1]]"] records
      unless (result == (ExitSuccess,unlines (map show sizes),"")) (fail ("wide staging " ++ show result))
  -- Both alternatives escape through the same local. A wide size
  -- annotation can become part of the payload alongside either tree.
  check "escaping branch local" $ do
    let keep = unlines
          [ "step ((n,m),(s,i)) ="
          , "  let x = if m == 0 then treeCons (natTree n) s else treeCons (natTree m) i"
          , "  in (treeCons x x,0)" ]
        wideTree = "[1,18446744073709551616]"
    kept <- run (buildBundle "Root" [("Root",keep)] libraryFiles)
    (step, cost :| helpers) <- either fail pure (decodeBuild kept)
    linked cost helpers $ \predict ->
      forM_ [(wideTree,["0","0","0"]),("[1]",[wideTree,"0","0"])] $ \(seed,inputs) -> do
        (status,out,err) <- predict ["--state",seed,"--stream-reserve"] (unlines inputs)
        unless (status == ExitSuccess && null err) (fail (show (status,out,err)))
        checkDispatch step seed inputs out
  check "numeral tags" $ do
    numeral <- run (request "step (_, (_,i)) = (0,withNat 0 (\\_ -> 1) i)")
    tag :| moreTags <- either fail pure (decode numeral)
    unless (null moreTags) (fail "withNat emitted a traversal")
    linked tag moreTags $ \execute -> do
      result <- execute ["--instructions","10"]
        "0\n3\n18446744073709551616\n(0,3)\n(0,(1,0))\n(1,2)\n"
      unless (result == (ExitSuccess,"1\n1\n1\n1\n0\n0\n",""))
        (fail ("native numeral tags: " ++ show result))
  check "mutual recursion" $ do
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
  check "early return and rollback" $ do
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
  check "large arms" $ do
    -- Each arm takes over 256 KB, so the compiler assembles the two apart.
    -- Wrong numbers for the root sets of the first would lose live cells.
    let bindings = 120 :: Int
        wide = 2^(64 :: Int) :: Integer
        arm name = unlines ((name ++ " s n w =") : "  let x0 = s+w" : "      x1 = n+w" : "      x2 = w*w" :
          ["      x" ++ show i ++ " = x" ++ show (i-1) ++ "*3+x" ++ show (i-3) ++ "+w" | i <- [3 .. bindings-1]] ++
          ["  in (x" ++ show (bindings-3) ++ ",(x" ++ show (bindings-2) ++ ",x" ++ show (bindings-1) ++ "))"])
        answer (s,n) = show (iterate (\(x,y,z) -> (y,z,z*3+x+wide)) (s+wide,n+wide,wide*wide) !! (bindings-3))
        spaced = concatMap (\c -> if c == ',' then ", " else [c])
    large <- run (request (arm "left" ++ arm "right" ++
      "step ((s,n),_) = (s+1,let w = " ++ show wide ++ " in if n == 0 then left s n w else right s n w)\n"))
    arms :| none <- either fail pure (decode large)
    linked arms none $ \execute -> forM_ ["40","64"] $ \cells -> do
      result <- execute ["--cells",cells] "0\n1\n2\n"
      unless (result == (ExitSuccess,unlines (map (spaced . answer) [(0,0),(1,1),(2,2)]),""))
        (fail ("large arms: " ++ show (cells,result)))
  check "nested descent" $ do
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
  check "unchanged nested ranks" $ do
    reject run 90 (unlines
      [ "grid 0 0 m = 0"
      , "grid n 0 m = grid (n-1) m m"
      , "grid n j m = if j == 1 then grid n j m else grid n (j-1) m"
      , "step ((n,m),_) = (0,grid n n m)" ])
  -- One arm projects from a known pair. Its sibling still needs the
  -- whole pair, so the backward pass must keep the original definition.
  check "escaping pair across branches" $ do
    let escape = "step ((s,n),_) = let p = (s,n) in if n > 2 then (s,p) else (s,(snd p,fst p))"
    pair :| pairBodies <- run (request escape) >>= either fail pure . decode
    linked pair pairBodies $ \execute -> do
      result <- execute ["--state","9"] "1\n3\n4\n2\n"
      unless (result == (ExitSuccess,"(1, 9)\n(9, 3)\n(9, 4)\n(2, 9)\n",""))
        (fail ("escaping pair across branches: " ++ show result))
  -- At the second call only the head of the first list remains live.
  -- Keeping the caller's whole frame rooted requires 131 cells here.
  check "dead caller roots" $ do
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
  check "branch-specific roots" $ do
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
  check "slot reuse" $ do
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
  check "wide frame roots" $ do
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

-- Hand-written plans reach encodings that lowering avoids.
emitterChecks :: Checks ()
emitterChecks = do
  let decode = decodeNative "nl_main"
      emitter =
        [ "import Bundle", "import MachineCode", "import SourceRequest", "import X86"
        , "emitted plan = respond (mapLeft (\\e -> (\"Client\",e)) (emitPlan plan))" ]
      emit label body = do
        program <- loadClient
          (emitter ++ "step _ =" : body)
        StepChecks.run program label zeroV >>= either fail pure . decode
  -- List matches must test the value directly. Scanning the spine of
  -- each successive tail makes a linear traversal quadratic. Exercise
  -- a saved operand, a computed operand and both encodings of zero.
  check "zero comparisons" $ do
    tests :| testBodies <- emit "native zero comparisons"
      [ "  let input = sn Second"
      , "      eq a b = Seq (Fan a b) (Use 4)"
      , "      positive = Seq (Fan nil (ReadSlot 0)) (Use 3)"
      , "      answers = fields [eq (ReadSlot 0) nil,eq (literal 0) input,positive]"
      , "  in (0,emitted (NativePlan [] (Straight (LetSlot input (Fan nil answers)))))" ]
    when ("nl_x64_prim2" `elem` concatMap (map relSymbol . elfRelocs) (tests:testBodies))
      (fail "zero comparison emitted a general arithmetic call")
    linked tests testBodies $ \execute -> do
      let inputs = [zeroV,N 256,N (2^(64::Int)),pairV zeroV (pairV (N 1) zeroV),listV [N 3,N 4]]
          answer v = if isZero v then listV [N 1,N 1,zeroV] else listV [zeroV,zeroV,N 1]
      result <- execute [] (unlines (map showVal inputs))
      unless (result == (ExitSuccess,unlines (map (showVal . answer) inputs),""))
        (fail ("native zero comparisons: " ++ show result))
  -- Both arguments are computed. A tagged operand on either side must
  -- preserve the general tree semantics, including monus returning a tail.
  check "tree arithmetic" $ do
    trees :| treeBodies <- emit "native tree arithmetic"
      [ "  let op i = Seq (Fan First Second) (Use i)"
      , "      root = Seq (sn Second) (Fan nil (fields (map op (indices 5))))"
      , "  in (0,emitted (NativePlan [] (Straight root)))" ]
    linked trees treeBodies $ \execute -> do
      let values = [zeroV,N 1,N 3,listV [N 7,N 8,N 9],pairV zeroV (numbers 1 8)]
          inputs = [pairV x y | x <- values, y <- values]
          answer v = listV [primVal p v | p <- take 5 allPrims]
      result <- execute [] (unlines (map showVal inputs))
      unless (result == (ExitSuccess,unlines (map (showVal . answer) inputs),""))
        (fail ("native tree arithmetic: " ++ show result))
  -- Comparisons stop at the end of the shorter spine. Cover ties and
  -- near ties between numerals, ordinary prefixes and wide suffixes
  -- through both helpers. Monus walks the same prefixes, and its count
  -- can outgrow a tagged value when it reaches a wide suffix.
  check "spine order" $ do
    orders :| orderBodies <- emit "native spine order"
      [ "  let split i = Seq (Fan First Second) (Use i)"
      , "      root = Seq (sn Second) (Fan nil (fields [split 1,split 3,split 4,Use 1,Use 3,Use 4]))"
      , "  in (0,emitted (NativePlan [] (Straight root)))" ]
    linked orders orderBodies $ \execute -> do
      let limit = 2^(63::Int)
          ordinary n = pairV (N 5) (N n)
          values = [zeroV,N 1,N 2,N 3,listV [N 7,N 8],listV [zeroV,N 8],listV [N 7,N 8,N 9],
                    N (limit-1),N limit,N (limit+1),N (2*limit),N (limit*limit),
                    ordinary (limit-2),ordinary (limit-1),ordinary limit,ordinary (2*limit-1),
                    pairV (N 6) (ordinary (limit-1))]
          inputs = [pairV x y | x <- values, y <- values]
          answer v = let rs = [primVal p v | p <- [PMonus,PLt,PEq]] in listV (rs ++ rs)
      result <- execute [] (unlines (map showVal inputs))
      unless (result == (ExitSuccess,unlines (map (showVal . answer) inputs),""))
        (fail ("native spine order: " ++ show result))
  -- Raw division is total even though source divisors must be positive.
  -- A remainder can retain the actual subtree, including its left fields.
  check "division" $ do
    parts :| partBodies <- emit "native division"
      [ "  let part side = DivPart side First Second"
      , "      both = Seq (Fan First Second) (Use 5)"
      , "      results = fields [part False,part True,both]"
      , "  in (0,emitted (NativePlan [] (Straight (Seq (sn Second) (Fan nil results)))))" ]
    linked parts partBodies $ \execute -> do
      let values = [zeroV,N 1,N 2,N 7,listV [N 7,N 8,N 9],N (2^(63::Int)),N (2^(129::Int)+1)]
          inputs = [pairV x y | x <- values, y <- values]
          answer v = let p = primVal PDivmod v in listV [fstV p,sndV p,p]
      result <- execute [] (unlines (map showVal inputs))
      unless (result == (ExitSuccess,unlines (map (showVal . answer) inputs),""))
        (fail ("native division: " ++ show result))
  -- Seventy shared levels need a wide count. Both reads must count
  -- each occurrence, including after collection and reuse of cells.
  check "node count" $ do
    counted :| defs <- emit "native node count"
      [ "  let double _ acc = Seq (Fan Pass Pass) acc"
      , "      grow = Seq (Skip 2) (foldr double Pass (indices 70))"
      , "      root = Fan nil (Seq grow (Fan (Account CountNodes) (Account CountNodes)))"
      , "  in (0,emitted (NativePlan [] (Straight root)))" ]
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
  check "locals" $ do
    local :| rest <- emit "native locals"
      [ "  let add = plus (ReadSlot 1) (ReadSlot 0)"
      , "      code = LetSlot (Skip 2) (LetSlot (literal 2) (Fan nil add))"
      , "  in (0,emitted (NativePlan [] (Straight code)))" ]
    let symbols = map relSymbol (elfRelocs local)
    unless (length (filter (== "nl_x64_cons") symbols) == 1 &&
            "nl_x64_prim2" `elem` symbols) (fail "materialized a local or primitive operand pair")
    linked local rest $ \execute -> do
      result <- execute [] "0\n5\n18446744073709551616\n"
      unless (result == (ExitSuccess,"2\n7\n18446744073709551618\n",""))
        (fail ("native local arithmetic: " ++ show result))
      (status,out,err) <- execute ["--instructions","2"] "5\n"
      unless (status /= ExitSuccess && "InstructionLimit" `isInfixOf` err && null out)
        (fail ("missing projection charge: " ++ show (status,out,err)))
  check "unencodable projection charge" $ do
    tooFar <- loadClient
      (emitter ++
      [ "step _ = (0,emitted (NativePlan [] (Straight (Skip 2147483648))))" ])
    refused <- StepChecks.run tooFar "unencodable projection charge" zeroV
    unless (blames "Client" 48 refused) (fail ("negative projection charge: " ++ diagnostic refused))
  -- Only a saved environment needs to rebuild the list of locals.
  -- Test reads spanning the frame and the underlying input, including
  -- a temporary between bindings, plus reconstruction in both branches.
  check "saved environment" $ do
    saved :| more <- emit "escaping native locals"
      [ "  let inside = fields [ReadSlot 0,ReadSlot 1,ReadSlot 3,First,Second,Pass]"
      , "      branch = LetSlot (literal 18446744073709551617) inside"
      , "      code = LetSlot (ReadSlot 0) (Fan nil (Test Second branch First))"
      , "  in (0,emitted (NativePlan [] (Straight (Seq (Skip 2) code))))" ]
    linked saved more $ \execute -> do
      let big = N (2^(64::Int)+1)
          env = listV [N 7,N 7,N 8]
          full = pairV big env
          expected = listV [big,N 7,N 8,full,N 3,pairV full (N 3)]
      result <- execute [] "([7,8],3)\n([7,8],0)\n"
      unless (result == (ExitSuccess,unlines (map showVal [expected,env]),""))
        (fail ("native environment: " ++ show result))

-- A two-node command selects a subtree of unknown size. The other
-- records exercise both traversal orders and stack compression.
selectedTree :: String -> [String]
selectedTree expr =
  [ "walk (PackFix []) = 0", "walk (PackFix (x:xs)) = " ++ expr
  , "firstTree (PackFix []) = PackFix []", "firstTree (PackFix (x:_)) = x"
  , "step ((_,n),(s,i)) = (s,walk (if n == 2 then firstTree i else if n == 0 then s else i))" ]

-- Two expansions of equal definitions in different branches. Every path
-- through them does enough work to pay for a call.
sharingProgram :: String -> [String]
sharingProgram other =
  let mix name lastTerm = name ++ " n s = if n > 4 then " ++ long "n" ++ lastTerm ++ " else " ++ long "s"
  in [mix "mix" "+1",mix "other" other,
      "step ((s,n),_) = if n < 8 then (s,mix n s) else (s,other n s + 100)"]

-- Add 44 in as many steps.
long :: String -> String
long x = x ++ concat (replicate 44 "+1")

-- The forecast visits the serial path. Check the trace independently
-- against a linked step with different schedules and refusal thresholds.
parallelChecks :: Runner -> Checks ()
parallelChecks run = do
  let compile make source = run (make "Root" [("Root",source)] [("Prelude","")])
        >>= either fail pure . decodeNative "nl_main"
      profile name = profileWithin name "100000000"
      profileWithin name = profileAt name "7"
      profileAt name seed limit program inputs expected = check name $ do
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
      -- Every sum takes a cell, so workers can fill the arena.
      wideFib = unlines ["fib n decreasing n",
        "fib n = if n < 2 then n + 18446744073709551616 else fib (n-1) + fib (n-2)",
        "step ((s,n),_) = (s+1,(s,fib n))"]
      independent = unlines ["f 0 x = x","f n x = f (n-1) (x+1)",
        "step ((s,n),_) = (s+1,(f n s + 3,f (n+1) (s*2)))"]
      batches = unlines ["f 0 x = x","f n x = f (n-1) (x+1)",
        "g 0 x = x","g k x = g (k-1) (f 3000 x + f 3001 x)",
        "step ((s,n),_) = (s+1,g n (18446744073709551616+s))"]
      -- Finished elements wait for their joins with a few live cells
      -- scattered among the ones they no longer need.
      rows = unlines ["junk 0 = []","junk n = n : junk (n-1)",
        "total [] = 0","total (x:xs) = x + total xs",
        "row 0 a = []","row n a = total (junk 30) + a : row (n-1) a",
        "range 0 = []","range n = n : range (n-1)",
        "map f [] = []","map f (x:xs) = f x : map f xs",
        "step ((s,n),_) = (s,map total (map (row n) (range 100)))"]
      dependent = unlines ["f 0 = 1","f n = f (n-1)",
        "step ((s,n),_) = (s+1,f (f n + 1))"]
      mapping next = unlines
        [ "f 0 a = a", "f n a = f (n-1) (a+1)"
        , "work k [] = []"
        , "work k (x:xs) = (if x < 2 then x else f x k) : work " ++ next ++ " xs"
        , "build 0 = []", "build n = n:build (n-1)"
        , "step ((s,n),_) = (s+1,work s (build n))" ]
  -- Tasks share one tally of the debits, so an attempt in parallel fits
  -- the exact budget of a serial run.
  let credits label rows budget debit expected = check label $ do
        let source = unlines (["f 0 x = x","f n x = f (n-1) (x+1)"] ++ rows ++
              ["step ((s,n),_) = (s+1,work n [1,2,3,4,5,6,7,8])"])
        code :| defs <- compile nativeBundle source
        linked code defs $ \execute -> do
          let attempt jobs n = execute ["--jobs",jobs,"--instructions",show (n :: Int),"--parallel-stats"] "100000\n"
          forM_ ["4","16"] $ \jobs -> do
            (status,out,err) <- attempt jobs budget
            unless (status == ExitSuccess && out == expected ++ "\n" &&
                    all (> 0) (counter "tasks" err) && all (\x -> x `elem` words err)
                      ["retries=0","attempt_debits=0","debits=" ++ show debit])
              (fail (label ++ " credit split: " ++ show (status,out,err)))
          (ok,answer,_) <- attempt "4" debit
          (bad,refused,why) <- attempt "4" (debit-1)
          unless (ok == ExitSuccess && answer == expected ++ "\n" && bad /= ExitSuccess && null refused &&
                  "InstructionLimit" `isInfixOf` why) (fail (label ++ " instruction threshold"))
  credits "recursive suffix" ["work k [] = 0","work k (x:xs) = f k x + work k xs"]
    1600000 800035 "800036"
  credits "map lanes" ["work k [] = []","work k (x:xs) = f k x : work k xs"]
    800043 800043 "[100001, 100002, 100003, 100004, 100005, 100006, 100007, 100008]"
  profile "shared decision" (unlines (sharingProgram "+1")) "1\n5\n11\n"
    (unlines (replicate 3 "(2, 2, 0, 0, 1, 0, 4, 1)"))
  -- Code between two recursive calls must not keep them apart, whether
  -- it is a call to shared code or another loop.
  let between first middle = unlines
        [ "h a b = " ++ long "a*a+b*a+b", "g 0 a = a", "g n a = g (n-1) (a+1)", "f 0 a = a"
        , "f n a = let x = f (n-1) a in let y = " ++ middle ++ " in let z = f (n-1) (a+1) in x + y % 7 + z"
        , "step ((s,n),_) = (s," ++ first ++ "f n s)" ]
  profile "shared code between calls" (between "h n s % 5 + " "h n a") "3\n10\n"
    "(39, 13, 7, 3, 1, 15, 4, 1)\n(5119, 34, 1023, 10, 16383, 50, 4, 1)\n"
  profile "loop between calls" (between "" "g 9 a") "3\n10\n"
    "(108, 42, 7, 3, 1, 12, 4, 1)\n(15348, 133, 1023, 10, 32765, 40, 4, 1)\n"
  -- All three recursive calls are offered at once. The choice waits for
  -- the first one and has recursive calls itself.
  let three first = unlines
        [ "h a b = if a < 5 then " ++ long "a*a+b*a+b" ++ " else " ++ long "a*a+b", "f 0 a = a"
        , "f n a = let x = f (n-1) a in let y = (if h n a % 2 == 1 then f (n-3) (x%5) else x) in " ++
          "let z = f (n-1) (a+1) in let w = f (n-4) (a+2) in x + y + z + w"
        , "step ((s,n),_) = (s," ++ first ++ "f n s)" ]
  profile "three recursive calls" (three "") "3\n10\n"
    "(58, 15, 14, 6, 1, 21, 4, 1)\n(14859, 232, 3796, 20, 32765, 70, 4, 1)\n"
  profile "three calls and shared code" (three "h n s % 5 + ") "3\n10\n"
    "(66, 19, 14, 6, 1, 21, 4, 1)\n(16758, 276, 3796, 20, 40956, 70, 4, 1)\n"
  profile "ordered map trace" (mapping "k") "0\n3\n4\n8\n9\n" (unlines
    ["(5, 5, 0, 0, 1, 0, 4, 1)", "(29, 18, 3, 3, 7, 9, 10, 7)",
     "(40, 22, 4, 4, 9, 12, 12, 9)", "(94, 38, 8, 8, 17, 24, 20, 17)",
     "(110, 42, 9, 9, 19, 27, 22, 19)"])
  -- The operands of an element's first call are ready before the call on the
  -- tail. The whole element still runs beside the rest of the list.
  let nested first = unlines
        [ "f 0 a = a", "f n a = f (n-1) (a+1)"
        , "work [] = []", "work (x:xs) = f " ++ first ++ " (x+1)) : work xs"
        , "build 0 = []", "build n = n:build (n-1)"
        , "step ((s,n),_) = (s+1,work (build n))" ]
  profile "nested calls trace" (nested "300 (f 200") "5\n40\n"
    "(2550, 528, 5, 5, 11, 10, 14, 11)\n(20365, 668, 40, 40, 49227, 80, 84, 81)\n"
  -- Elements beyond the first thousand must not run in series.
  check "long map" $ do
    long :| others <- compile nativeBundle (nested "3000 (f 2000")
    linked long others $ \execute -> do
      (status,out,err) <- execute ["--state","7","--jobs","4","--cells","2000000",
                                  "--instructions","100000000","--parallel-stats"] "4000\n"
      unless (status == ExitSuccess && out == showVal (listV (map N [9001,9000..5002])) ++ "\n" &&
              all (> 1500) (counter "tasks" err) && counter "serial_finishes" err == [0])
        (fail ("long map: " ++ show (status,take 200 out,err)))
  check "ordered map" $ do
    ordered :| kernels <- compile nativeBundle (mapping "k")
    linked ordered kernels $ \execute -> do
      let inputs = "0\n3\n4\n8\n9\n"
          answers = unlines ["0","[11, 10, 1]","[13, 12, 11, 1]",
            "[18, 17, 16, 15, 14, 13, 12, 1]","[20, 19, 18, 17, 16, 15, 14, 13, 1]"]
      forM_ ["1","2","4"] $ \jobs -> do
        let attempt limit = execute ["--state","7","--jobs",jobs,"--instructions",limit]
        result <- attempt "110" inputs
        unless (result == (ExitSuccess,answers,"")) (fail ("ordered map: " ++ show result))
        (status,out,err) <- attempt "109" "9\n3\n"
        unless (status /= ExitSuccess && out == "[10, 9, 1]\n" && "InstructionLimit" `isInfixOf` err)
          (fail ("map rollback: " ++ show (status,out,err)))
      -- The debit clock makes the same tasks for every worker count.
      counts <- forM ["2","3","4","4"] $ \jobs -> do
        (status,out,err) <- execute ["--state","7","--jobs",jobs,"--parallel-stats"] "300\n"
        unless (status == ExitSuccess && out == showVal (listV (map N ([307,306..9] ++ [1]))) ++ "\n")
          (fail ("map tasks: " ++ show (status,out,err)))
        pure (counter "tasks" err)
      unless (all (== take 1 (concat counts)) counts && all (all (> 0)) counts && counts /= [[],[],[],[]])
        (fail ("task counts: " ++ show counts))
  -- An evolving argument disqualifies the loop even if the calls
  -- within an iteration can still be scheduled as an independent pair.
  check "loop-carried argument" $ do
    carry :| more <- compile nativeBundle (mapping "(k+1)")
    linked carry more $ \execute -> do
      (status,out,err) <- execute ["--state","7","--jobs","4","--parallel-stats"] "4\n"
      unless (status == ExitSuccess && out == "[11, 11, 11, 1]\n" && counter "tasks" err == [0])
        (fail ("loop-carried argument: " ++ show (status,out,err)))
  -- Short pairs and several collections must leave the later map eligible.
  -- Check tasks, since an actual steal depends on worker wakeup time.
  check "scheduling after cheap calls" $ do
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
              all (>= 3) (counter "tasks" err) && "collections=0" `notElem` words err)
        (fail ("scheduling after cheap calls: " ++ show (status,out,err)))
  profile "dependent calls trace" dependent "8\n" "(15, 15, 0, 0, 1, 0, 4, 1)\n"
  profile "independent calls trace" independent "0\n8\n" "(6, 4, 1, 1, 2, 0, 5, 2)\n(22, 12, 1, 1, 2, 0, 5, 2)\n"
  -- The accumulated sum becomes the next record's countdown. Taking the
  -- left child instead reaches zero in one visit on a numeric input.
  let savedCount child = unlines
        [ "go (PackFix []) = 7", "go (PackFix (x:xs)) = go " ++ child ++ " + 5"
        , "spin 0 x = x", "spin n x = spin (n-1) (x+1)"
        , "step ((s,_),(_,i)) = (go i,spin s 0)" ]
      spines = "1000000000000\n[7]\n0\n"
  profileWithin "saved spine count" "350" (savedCount "(PackFix xs)") spines
    (unlines ["(1000000000012, 1000000000003, 1, 1, 16383, 0, 4, 1)",
              "(5000000000013, 5000000000010, 1, 1, 16383, 0, 5, 1)",
              "(17, 15, 1, 1, 1, 0, 4, 1)"])
  profile "saved left count" (savedCount "x") spines
    (unlines ["(14, 10, 1, 1, 1, 1, 4, 1)", "(21, 15, 1, 1, 1, 1, 5, 1)", "(22, 20, 1, 1, 1, 0, 4, 1)"])
  -- Either parameter can count down. The first sum fits below
  -- 2^128 and the second crosses it. A wide countdown also allocates
  -- for every decrement whose result is at least 2^63.
  let stride result = unlines
        [ "go x 0 = x", "go x n = go (5+x) (n-1)", "step ((s,n),_) = " ++ result ]
  profileAt "stride across two limbs" "340282366920938463463374607431768211448" "160" (stride "(s,go s n)") "0\n1\n2\n20\n"
    (unlines ["(3, 3, 0, 0, 1, 0, 8, 1)", "(4, 4, 0, 0, 3, 0, 10, 3)",
              "(5, 5, 0, 0, 6, 0, 13, 6)", "(23, 23, 0, 0, 60, 0, 67, 60)"])
  profileWithin "stride with a wide countdown" "160" (stride "(s,go s n)") "9223372036854775810\n"
    "(9223372036854775813, 9223372036854775813, 0, 0, 12912720851596686142, 0, 12912720851596686147, 12912720851596686142)\n"
  profileAt "stride with a wide start" "1000000000000" "160" (stride "let r = go n s in (r,r)") "5\n0\n"
    "(1000000000003, 1000000000003, 0, 0, 1, 0, 4, 1)\n(5000000000008, 5000000000008, 0, 0, 1, 0, 4, 1)\n"
  -- Adding to the counter instead of the accumulator leaves state 2.
  profile "changing counter" (unlines ["go 0 x = x","go n x = go (n-1) (n+1)",
                    "step ((s,n),_) = let r = go s n in (r,r)"]) "2\n0\n"
    "(10, 10, 0, 0, 1, 0, 4, 1)\n(5, 5, 0, 0, 1, 0, 4, 1)\n"
  profile "fibonacci trace" fib "0\n1\n8\n"
    "(3, 3, 0, 0, 2, 0, 5, 2)\n(3, 3, 0, 0, 2, 0, 5, 2)\n(135, 17, 33, 7, 2, 14, 5, 2)\n"
  -- Reversing the two calls changes which root frame compresses.
  -- The first result becomes the next record's state and hence its rank.
  profileWithin "reversed calls" "500" (binary "n" "f (n-2) + f (n-1)" "(f n,f s)") "2\n3\n5\n0\n"
    (unlines ["(89, 15, 22, 7, 1, 12, 4, 1)", "(13, 7, 3, 3, 1, 4, 4, 1)",
              "(37, 11, 9, 5, 1, 8, 4, 1)", "[33, 11, 8, 5, 0, 8, 3]"])
  -- Both children skip two ranks. At rank two three links compress.
  profileWithin "equal ranks" "500" (binary "0" "f (n-2) + f (n-2)" "(s,f n)") "2\n3\n8\n"
    (unlines ["(7, 5, 1, 1, 1, 2, 4, 1)", "(7, 5, 1, 1, 1, 2, 4, 1)",
              "(63, 11, 15, 4, 1, 8, 4, 1)"])
  -- Rank 64 produces a one-limb sum. Rank 65 pays twice for that
  -- subtree and once for a two-limb sum.
  profileWithin "wide equal ranks" "500" (binary "n" "f (n-1) + f (n-1)" "(s,f n)") "64\n65\n"
    (unlines
      [ "(36893488147419103231, 129, 9223372036854775807, 63, 75548640353877470218, 126, 5, 2)"
      , "(73786976294838206463, 131, 18446744073709551615, 64, 151097280707754940437, 128, 8, 5)" ])
  -- Identical visit counts, different saved results. Use the full trace.
  profile "product of calls" (binary "n" "f (n-2) * f (n-1)" "(s,f n)") "8\n"
    "(135, 17, 33, 7, 1, 14, 4, 1)\n"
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
            cells = 1 + limbs
            work = 3 + 29*trips
        in "(" ++ intercalate ", " (map show
             [work,3+9*trips,7*trips,4,cells + 8191*(work `div` 4000 + 1),6,cells+3,cells]) ++ ")\n"
  forM_ [(chain,[2,5]),("x + (f 3 + f 4)",[5])] $ \(update,offsets) ->
    profileWithin ("loop with " ++ update) "1500" (loopWith update stable) (show trips ++ "\n") (expectedLoop offsets)
  -- The second iteration crosses the immediate boundary between its
  -- two additions. A constant charge per trip misses that split.
  profileAt "loop splitting an immediate" "9223372036854775800" "1000" (loopWith chain stable) "2\n3\n"
    "(61, 21, 14, 4, 2, 6, 5, 2)\n(90, 30, 21, 4, 4, 6, 7, 4)\n"
  profileAt "loop splitting a limb" "18446744073709551608" "1000" (loopWith "x + f 0 + f 0" stable) "10\n"
    "(53, 33, 10, 1, 21, 0, 26, 21)\n"
  -- A surrounding fork uses the loop result as the next record's
  -- state. Duplicating x invalidates the additive shortcut.
  let stream = "(go n s,f (s % 7))"
  profileWithin "loop result as state" "1000" (loopWith chain stream) "2\n0\n"
    "(63, 21, 15, 5, 1, 6, 4, 1)\n(13, 7, 3, 3, 1, 4, 4, 1)\n"
  profile "duplicated accumulator" (loopWith "x + x + f 4" stream) "2\n0\n"
    "(43, 21, 9, 4, 1, 6, 4, 1)\n(9, 5, 2, 2, 1, 2, 4, 1)\n"
  -- Same node count and height can hide different compression. Check
  -- both visit orders, including the single-node case and a numeric
  -- subtree entered with an ordinary continuation already pending.
  let countTree = unlines . selectedTree
      trees = "0\n1\n3\n(0,(1,0))\n(1,1)\n[7]\n"
  profileWithin "tree in head order" "200" (countTree "1 + walk x + walk (PackFix xs)") trees
    (unlines ["(31, 17, 7, 7, 1, 3, 4, 1)", "(7, 5, 1, 1, 1, 1, 4, 1)",
              "(15, 9, 3, 3, 1, 3, 4, 1)", "(15, 9, 3, 3, 1, 3, 6, 1)",
              "(15, 7, 3, 2, 1, 3, 5, 1)", "(35, 19, 8, 8, 1, 4, 5, 1)"])
  profileWithin "tree in tail order" "200" (countTree "walk (PackFix xs) + walk x + 1") trees
    (unlines ["(31, 17, 7, 7, 1, 3, 4, 1)", "(7, 5, 1, 1, 1, 1, 4, 1)",
              "(15, 9, 3, 3, 1, 3, 4, 1)", "(15, 9, 3, 3, 1, 3, 6, 1)",
              "(15, 7, 3, 2, 1, 3, 5, 1)", "(35, 19, 8, 8, 1, 4, 5, 1)"])
  check "no fork across a dependency" $ do
    noFork :| noDefs <- compile nativeBundle dependent
    when ("nl_x64_claim" `elem` concatMap (map relSymbol . elfRelocs) (noFork:noDefs))
      (fail "fork across a transitive data dependency")
  check "independent calls" $ do
    pair :| helpers <- compile nativeBundle independent
    linked pair helpers $ \execute -> do
      (status,out,err) <- execute ["--state","7","--jobs","2","--parallel-stats"] "100000\n100001\n"
      unless (status == ExitSuccess && out == "(100010, 100015)\n(100012, 100018)\n" &&
              counter "tasks" err == [1,1] &&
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
  check "recovery, rollback and stack limits" $ do
    root :| defs <- compile nativeBundle wideFib
    linked root defs $ \execute -> do
      let attempt jobs cells budget = execute ["--state","7","--jobs",jobs,
            "--cells",cells,"--instructions",budget] "20\n5\n"
          answer s f g = showVal (pairV (N s) (N (f+g*2^(64::Int)))) ++ "\n"
          first = answer 7 6765 10946
          expected = (ExitSuccess,first ++ answer 8 5 8,"")
      forM_ ["1","2","4"] $ \jobs -> do
        forM_ ["1024","50000"] $ \cells -> do
          result <- attempt jobs cells "43783"
          unless (result == expected) (fail ("parallel recovery: " ++ show result))
        (status,out,err) <- attempt jobs "50000" "43782"
        unless (status /= ExitSuccess && out == answer 7 5 8 && "InstructionLimit" `isInfixOf` err)
          (fail ("parallel rollback: " ++ show (status,out,err)))
      -- Whether tasks run out of space depends on how they overlap. Every
      -- run must succeed, and in so small an arena nearly all fall back.
      recovered <- forM [1 .. 20 :: Int] $ \_ -> do
        (status,out,err) <- execute ["--state","7","--jobs","4","--cells","400","--parallel-stats"] "20\n"
        unless (status == ExitSuccess && out == first && "retries=0 debits=43783 " `isInfixOf` err)
          (fail ("parallel allocation fallback: " ++ show (status,out,err)))
        pure ("serial_finishes=1" `elem` words err)
      unless (or recovered) (fail "no parallel allocation fallback")
      -- Tasks collect while others run. This step allocates ten arenas and
      -- its caller always has tasks outstanding after the first beat. Idle
      -- heaps have to give up their garbage, or some runs would fall back.
      forM_ (concat (replicate 10 ["2","4","8"])) $ \jobs -> do
        (done,value,stats) <- execute ["--state","7","--jobs",jobs,"--cells","50000",
                                       "--instructions","10000000","--parallel-stats"] "24\n"
        unless (done == ExitSuccess && value == answer 7 46368 75025 &&
                counter "attempt_cells" stats == [525175] && all (> 0) (counter "collections" stats) &&
                all (`isInfixOf` stats) ["retries=0","serial_finishes=0"])
          (fail ("concurrent collection: " ++ show (jobs,done,value,stats)))
      -- No worker needs a deeper stack than the serial run. Nineteen
      -- frames of two words are pending at the deepest call. A steal can
      -- split that path, so only the serial run must refuse a lower limit.
      forM_ (replicate 20 "4" ++ ["1"]) $ \jobs -> do
        let deep words' = execute ["--state","7","--jobs",jobs,"--cells","500000",
                                     "--stack",words',"--parallel-stats"] "20\n"
        (done,value,stats) <- deep "38"
        unless (done == ExitSuccess && value == first &&
                all (`isInfixOf` stats) ["retries=0","serial_finishes=0"])
          (fail ("worker stack: " ++ show (jobs,done,value,stats)))
        when (jobs == "1") $ do
          (refused,none,why) <- deep "37"
          unless (refused /= ExitSuccess && null none && "StackExhausted" `isInfixOf` why)
            (fail ("stack limit: " ++ show (refused,none,why)))
  -- A worker that waits for a task can run another one on its own stack.
  -- That task needs a word more than the serial run, which is not counted.
  check "stack of a task run in place" $ do
    let source = unlines
          [ "hits (PackFix []) = 0", "hits (PackFix (x:xs)) = hits x + hits (PackFix xs)"
          , "step (_, (s,i)) = (s,hits (restTree i))" ]
    root :| defs <- run (nativeBundle "Root" [("Root",source)] libraryFiles) >>= either fail pure . decodeNative "nl_main"
    linked root defs $ \execute -> do
      let tree = foldr (\_ t -> "(" ++ t ++ ", 3000)") "0" [1..10 :: Int]
          input = "[" ++ intercalate ", " (replicate 8 tree) ++ "]\n"
      forM_ (concat (replicate 5 ["1","2","4"])) $ \jobs -> do
        (status,out,err) <- execute ["--jobs",jobs,"--stack","17","--parallel-stats"] input
        unless (status == ExitSuccess && out == "0\n" && (jobs == "1" || "retries=0" `isInfixOf` err))
          (fail ("task in place: " ++ show (jobs,status,out,err)))
  -- Each batch fits individually. The stream allocates almost ten
  -- arenas per record, retaining a wide accumulator across collections.
  check "collection and late refusal" $ do
    batch :| calls <- compile nativeBundle batches
    linked batch calls $ \execute -> do
      let attempt limit = execute ["--jobs","4","--cells","39000",
                                   "--instructions",limit,"--parallel-stats"]
          answers = unlines ["79228162514264363367642687631","79228162514264363371937654927"]
          reclaimed line = "retries=0 debits=192195 " `isInfixOf` line &&
            "serial_finishes=0" `elem` words line && "collections=0" `notElem` words line &&
            "tasks=21" `elem` words line
      (status,out,err) <- attempt "192195" "32\n32\n"
      unless (status == ExitSuccess && out == answers && map reclaimed (lines err) == [True,True])
        (fail ("parallel collection: " ++ show (status,out,err)))
      -- A late refusal needs the original boundary even after collection.
      (failure,next,report) <- attempt "192194" "32\n2\n"
      unless (failure /= ExitSuccess && next == "73786976294838224467\n" &&
              "InstructionLimit" `isInfixOf` report && "retries=1" `elem` words report)
        (fail ("rollback after collection: " ++ show (failure,next,report)))
  -- Packing the results leaves enough space at 60,000 cells. One worker
  -- needs 10,129, and there the others have to give up their results.
  check "finished tasks" $ do
    sums :| elements <- compile nativeBundle rows
    linked sums elements $ \execute -> do
      let answer = show [100*(465+a) | a <- [100,99 .. 1 :: Int]]
          spaced = concatMap (\c -> if c == ',' then ", " else [c]) answer
      forM_ [(cells,jobs) | cells <- ["10200","60000"], jobs <- ["1","2","4","8"], _ <- [1 .. 5 :: Int]] $
        \(cells,jobs) -> do
          (status,out,err) <- execute ["--jobs",jobs,"--cells",cells,"--parallel-stats"] "100\n"
          unless (status == ExitSuccess && out == spaced ++ "\n" && "retries=0" `elem` words err &&
                  (cells == "10200" || "serial_finishes=0" `elem` words err))
            (fail ("finished tasks: " ++ show (cells,jobs,status,out,err)))

counter :: String -> String -> [Integer]
counter name err = [read value | Just value <- map (stripPrefix (name ++ "=")) (words err)]

-- Every measurement links the same driver. Compile it once per run.
measureObject :: BS.ByteString
measureObject = unsafePerformIO (compileC ["-O2"] "self-host/MeasureNative.c")
{-# NOINLINE measureObject #-}

-- Read the runtime counters independently of the generated forecast.
-- The measured stack is the least --stack that completes the step.
checkDispatch :: NonEmpty ElfInput -> String -> [String] -> String -> IO ()
checkDispatch (entry :| bodies) initial inputs reports =
  programFile $ \exe -> do
    linkObjects ["-Wl,--wrap=nl_x64_prim2"] exe [buildElfModule entry bodies,arenaObject,measureObject]
      >>= either fail pure
    (status,actual,err) <- readProcessWithExitCode exe (initial:inputs) ""
    unless (status == ExitSuccess && null err && length (lines actual) == length inputs
            && length (lines reports) == length inputs) (fail (show (status,actual,err,reports)))
    let counters s = do
          v <- either fail pure (parseVal s)
          let field i = spineLen (fstV (iterate sndV v !! i))
          pure (field 0,field 1,field 2,spineLen (sndV (sndV (sndV v))))
    forM_ (zip (lines actual) (lines reports)) $ \(observed,report) -> do
      (ticks,stack,live,fresh) <- counters observed
      (time,words,space,allocation) <- counters report
      unless (ticks == time && live <= space && fresh <= allocation && stack == words)
        (fail ("native dispatch " ++ observed ++ " exceeds forecast " ++ report))

-- Two monoids over the same carrier, an odd split, partial applications
-- and a captured input. Each split adds two debits to the unsplit 41.
orderedFoldChecks :: Runner -> IO ()
orderedFoldChecks run = do
  let source = unlines
        [ "implementation affine :: Monoid (Nat,Nat) where"
        , "  empty = (1,0)"
        , "  combine (a,b) (c,d) = (a*c,b*c+d)"
        , ""
        , "step (_, (s,i)) ="
        , "  let n = readNat 0 i"
        , "      digits = mapFold affine (\\x -> (10,x+n))"
        , "      total = mapFold (productMonoid addition multiplication) (\\x -> (x,x))"
        , "      xs = [1,2,3,4,5,6,7,8,9]"
        , "  in (s,(digits xs,total [1,2,3,4,5,6,7,8,9]))" ]
      inputs = "0\n1\n"
      outputs = "((1000000000, 123456789), 45, 362880)\n((1000000000, 234567900), 45, 362880)\n"
  reply <- run (buildBundle "Root" [("Root",source)] libraryFiles)
  (step :| bodies, cost :| helpers) <- either fail pure (decodeBuild reply)
  linked cost helpers $ \predict -> do
    result@(status,out,err) <- predict ["--jobs","4"] inputs
    unless (status == ExitSuccess && null err && lines out == replicate 2 "(45, 15, 43, 42)")
      (fail ("ordered fold forecast " ++ show result))
    checkDispatch (step :| bodies) "0" (lines inputs) out
  linked step bodies $ \execute -> forM_ ["1","4"] $ \jobs -> do
    result <- execute ["--jobs",jobs,"--instructions","45"] inputs
    unless (result == (ExitSuccess,outputs,"")) (fail ("ordered fold " ++ show result))

-- The independent forecast stream must advance the original state. Check
-- each prediction at the exact instruction threshold and one debit below.
forecastChecks :: Runner -> Checks ()
forecastChecks run = do
  let src = unlines
        [ "spread n decreasing n"
        , "spread n = if n < 2 then n else spread (n / 2) + spread (n - n / 2)"
        , "step ((s,n),_) = (s+1,spread (n+s))" ]
      compile make source = run (make "Root" [("Root",source)] [("Prelude","")])
      decode = either fail pure . decodeNative "nl_main"
  check "verification before forecasts" $ do
    rejected <- compile forecastBundle loop
    unless (fstV rejected == N 2) (fail "forecast bypassed verification")
  -- A meter debit alone cannot distinguish a size lookup from a whole
  -- traversal in a runtime helper. Check the emitted calls as well.
  let treeClock expr recount expected = check ("clock " ++ expr) $ do
        let source = unlines
              [ "walk (PackFix []) = 0"
              , "walk (PackFix (x:xs)) = walk x + walk (PackFix xs) + 1"
              , "step ((_,n),(s,i)) = (s," ++ expr ++ ")" ]
        code :| defs <- compile timeBundle source >>= decode
        let calls = map relSymbol (concatMap elfRelocs (code:defs))
        unless (null defs && ("nl_x64_nodes" `elem` calls) == recount)
          (fail ("unexpected tree predictor calls for " ++ expr ++ show calls))
        linked code defs $ \predict -> do
          result <- predict ["--instructions","1"] "8\n[7]\n[1,2,2]\n"
          unless (result == (ExitSuccess,unlines (replicate 3 expected),""))
            (fail ("tree predictor " ++ expr ++ show result))
  treeClock "walk i" False "1"
  -- Count both occurrences of the shared input and the two new links.
  treeClock "walk (PackFix [i,i])" False "1"
  -- A single unknown child prevents reuse for the entire pair.
  treeClock "walk (PackFix [i,if n == 0 then s else i])" True "75"
  -- Replacing both calls before pairing must remove the fork too.
  -- Two list links and two references to the old state contribute 2+2*n.
  check "weighted fold" $ do
    let weighted = unlines
          [ "walk (PackFix []) = 0"
          , "walk (PackFix (x:xs)) = walk (PackFix xs) + walk x + 3"
          , "step (_, (s,i)) = (PackFix [s,s],(walk s,walk i))" ]
    weightedRoot :| weightDefs <- compile nativeBundle weighted >>= decode
    unless (null weightDefs && all (\r -> relSymbol r `notElem` ["nl_x64_nodes","nl_x64_offer","nl_x64_fork"])
                                (elfRelocs weightedRoot))
      (fail "boundary fold still traverses or offers work")
    linked weightedRoot weightDefs $ \execute -> do
      let big = 2^(65::Int) :: Integer
          records = unlines ["[7]",show big,"3"]
          expected = unlines ["(24, 24)","(54, " ++ show (3*big) ++ ")","(114, 9)"]
      result <- execute ["--state","[1,2,2]","--instructions","1","--jobs","4"] records
      unless (result == (ExitSuccess,expected,"")) (fail ("weighted fold " ++ show result))
  -- Branching recursion with an invariant inner loop. Every non-base
  -- visit pays for two calls, two resumes and a seven-debit helper.
  check "nested visit count" $ do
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
  check "additive recursion" $ do
    additiveStep@(sumRoot :| sumBodies) <- compile nativeBundle counted >>= decode
    sumCost :| sumHelpers <- compile forecastBundle counted >>= decode
    linked sumCost sumHelpers $ \predict -> do
      let report jobs = predict ["--state","42","--jobs",jobs,"--instructions","64"] (unlines ranks)
      serial <- report "1"
      let expected = ["(3, 0, 4, 1)","(3, 0, 4, 1)","(7, 2, 4, 1)","(51, 10, 4, 1)",
                      "(931, 22, 4, 1)","(16723, 34, 4, 1)"]
      unless (serial == (ExitSuccess,unlines expected,"")) (fail (show serial))
      (status,out,err) <- report "2"
      unless (status == ExitSuccess && null err) (fail (show (status,out,err)))
      checkDispatch additiveStep "42" ranks out
    linked sumRoot sumBodies $ \execute -> do
      result <- execute ["--state","42","--jobs","1","--cells","39"] (unlines ranks)
      unless (result == (ExitSuccess,"1\n1\n2\n13\n233\n4181\n","")) (fail (show result))
  -- Both calls have the same lag. Resetting state compresses the next
  -- boundary. At rank 64 the sum and the compressed output need a limb.
  check "compressed boundary" $ do
    let repeated = unlines
          ["g n decreasing n","g n = if n < 2 then 1 else g (n-1) + g (n-1)",
           "step ((_,n),_) = (0,g n)"]
    resetRoot :| resetHelpers <- compile forecastBundle repeated >>= decode
    linked resetRoot resetHelpers $ \predict -> do
      result <- predict ["--state","42","--instructions","96"] "6\n6\n64\n"
      let expected = ["[127, 10, 3]","[127, 10, 1]",
                      "(36893488147419103231, 126, 68, 9223372036854775808)"]
      unless (result == (ExitSuccess,unlines expected,"")) (fail (show result))
  -- At state zero, the size header and the payload both compress.
  -- Cross the immediate threshold and two limb boundaries. The reserve
  -- includes operands hidden by compression and stays logarithmic.
  check "wide boundary" $ do
    wide :| wideBodies <- compile forecastBundle "step (_,(_,i)) = (0,i)" >>= decode
    linked wide wideBodies $ \predict -> do
      let values = [0,1,2^(63::Int),2^(64::Int),2^(128::Int)+1] :: [Natural]
          -- The final zero of (1,1,0) prints as a list terminator.
          expected = ["[1, 0, 1]","[1, 0, 1]","(1, 0, 8, 3)","(1, 0, 15, 6)","(1, 0, 22, 9)"]
      result <- predict [] (unlines (map show values))
      unless (result == (ExitSuccess,unlines expected,"")) (fail ("wide forecast: " ++ show result))
  -- The two loop parameters move through registers. There is no argument
  -- spine or state pair to construct at each back edge.
  check "fixed loop" $ do
    let count = unlines
          [ "count 0 a = a", "count n a = count (n-1) (a+1)"
          , "step ((s,n),_) = (s,count n s)" ]
    counter :| loops <- compile nativeBundle count >>= decode
    when (null loops || any ((== "nl_x64_cons") . relSymbol) (concatMap elfRelocs loops))
      (fail "allocated a tail-call environment")
    linked counter loops $ \execute -> do
      result <- execute ["--state","2","--cells","6","--instructions","1003"] "0\n1\n1000\n"
      unless (result == (ExitSuccess,"2\n3\n1002\n","")) (fail ("fixed loop: " ++ show result))
    meter :| meterBodies <- compile forecastBundle count >>= decode
    linked meter meterBodies $ \predict -> do
      let inputs = ["0","4","120"]
      (status,out,err) <- predict ["--state","2"] (unlines inputs)
      unless (status == ExitSuccess && null err && lines out == ["(3, 0, 4, 1)","(7, 0, 4, 1)","(123, 0, 4, 1)"])
        (fail ("tail transfer incurred allocation: " ++ show (status,out,err)))
      checkDispatch (counter :| loops) "2" inputs out
  -- Compare results, meter debits and cell bounds across suspensions.
  -- The measured run has ample space. The ordinary run must also work
  -- under the tighter limit, including collections while popping frames.
  let suspended name program cells samples reports = check name $ do
        let inputs = map fst samples
            expected = unlines (map snd samples)
            source = unlines program
        step@(code :| defs) <- compile nativeBundle source >>= decode
        forecastCode :| helpers <- compile forecastBundle source >>= decode
        linked code defs $ \execute -> do
          result <- execute ["--state","2","--cells",cells,"--stack","1000"] (unlines inputs)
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
  -- The proof calls g and g calls f. Erasing the assertion leaves f
  -- alone in its loop, so it can count with no continuation frames.
  let proofCycle count output =
        [ "f [] = 0", "f (_:xs) = " ++ count
        , "g [] = 0", "g (_:xs) = g xs + f xs"
        , "step (_, (s,PackFix xs)) = (s," ++ output ++ ")" ]
      asserted = "assert (\\_ -> g xs >= 0) (1 + f xs)"
  suspended "proof-only helper" (proofCycle asserted "f xs") "8"
    [("100","100")] (Just ["(103, 0, 4, 1)"])
  -- Give g its own recursion so specialization keeps it in both builds.
  -- When both helpers remain reachable, the surviving edge g -> f
  -- must not put them in one loop. Compare both the step and predictor.
  check "proof-only back edge" $ do
    let build count = compile buildBundle (unlines (proofCycle count "(f xs,g xs)"))
                      >>= either fail pure . decodeBuild
    plain <- build "1 + f xs"
    checked <- build asserted
    unless (plain == checked) (fail "erased call changed the native build")
  -- It must not count as another use of f either.
  let walk = ["walk (PackFix []) = 0","walk (PackFix (x:xs)) = 1 + walk x + walk (PackFix xs)"]
      padded = walk ++ ["f t = " ++ long "walk t"]
  check "proof-only expansion" $ do
    let build result = compile buildBundle (unlines (padded ++
          ["g 0 t = f t","g n t = g (n-1) t","step ((_,n),(s,i)) = (s," ++ result ++ ")"]))
          >>= either fail pure . decodeBuild
    plain <- build "f i"
    checked <- build "assert (\\_ -> g n i >= 0) (f i)"
    unless (plain == checked) (fail "erased call changed what is shared")
  -- Only share equal code, and only if every path pays for a call or the
  -- code is very large. A call back to the enclosing loop has to stay there.
  let optimizations program = do
        reply <- run (requestFiles (N 18) "Root" [("Root",unlines program)] [("Prelude","")])
        unless (isZero (fstV reply)) (fail (diagnostic reply))
        pure (map row (fromListV (sndV reply)))
      helpers name count program = check ("sharing " ++ name) $ do
        rows <- optimizations program
        unless (take 1 rows == [(123,listV [N count])]) (fail (name ++ show (take 1 rows)))
      wide k = "f n s = if n > 4 then n else s" ++ concat (replicate k "+1")
      twice = "step ((s,n),_) = (s,f n s*f s n)"
  helpers "equal" 1 (sharingProgram "+1")
  helpers "literal" 0 (sharingProgram "+2")
  helpers "cheap path" 0 [wide 100,twice]
  helpers "large code" 1 [wide 2000,twice]
  helpers "own loop" 0
    ["f g n m = let k = g n in " ++ long "k*m","walk 0 = 1","walk n = f walk (n-1) n + f walk (n-1) (n*n)",
     "step ((_,n),(s,_)) = (s,walk n)"]
  -- A limit makes the step smaller until nothing is left to share. Each
  -- version gives the same answers, and a forecast describes its own version.
  check "size limit" $ do
    let source = unlines
          [ "f n s = if n > 4 then n + s else " ++ long "n*s"
          , "g n s = if n > s then n" ++ concat (replicate 18 "+1") ++ " else " ++ long "s*s+n"
          , "step ((s,n),_) = (s,f n s*f s n + f (n+1) s*g n s + g s n*g (n+1) s + g n 3)" ]
        inputs = ["0","3","9"]
        ask request limit = run (maybe id limitSize limit (request "Root" [("Root",source)] [("Prelude","")]))
        answers (root :| others) use = linked root others $ \execute -> do
          (status,out,err) <- execute ["--state","2"] (unlines inputs)
          unless (status == ExitSuccess && null err) (fail err)
          use out
        shrink limit = do
          reply <- ask nativeBundle limit
          if isZero (fstV reply) then do
              code <- either fail pure (decodeNative "nl_main" reply)
              let size = sum (fmap (BS.length . elfText) code)
              unless (maybe True (size <=) limit) (fail (show (size,limit)))
              cost <- ask forecastBundle limit >>= either fail pure . decodeNative "nl_main"
              answers cost (checkDispatch code "2" inputs)
              answers code $ \out -> unless (out == "5177\n4858\n4589\n") (fail out)
              (sizes,fewest) <- shrink (Just (size-1))
              pure (size:sizes,fewest)
          else case map row (drop 1 (fromListV (sndV reply))) of
              (85,fewest):_ -> pure ([],decodeText fewest)
              _ -> fail (diagnostic reply)
    (sizes,fewest) <- shrink Nothing
    unless (length sizes > 2 && map show (take 1 (reverse sizes)) == [fewest]) (fail (show (sizes,fewest)))
    unlimited <- run (limitSize 0 (nativeBundle "Root" [("Root",source)] [("Prelude","")]))
    unless (fstV unlimited == N 1) (fail "accepted an empty limit")
  -- A recursion that only dead code calls has the same expansions as the
  -- rest. They are not in the program, so they cannot make sharing pay.
  check "dead code and sharing" $ do
    let program end = unlines ["f n = n" ++ concat (replicate 32 "+1"),"g 0 n = f n","g k n = g (k-1) n",
                               "step ((s,n),_) = (s,f n + " ++ end ++ ")"]
        ask limit end = run (maybe id limitSize limit (nativeBundle "Root" [("Root",program end)] [("Prelude","")]))
    live <- ask Nothing "1"
    dead <- ask Nothing "fst (1,g n n)"
    unless (isZero (fstV live) && live == dead) (fail "dead code changed the step")
    size <- either fail (pure . sum . fmap (BS.length . elfText)) (decodeNative "nl_main" live)
    limited <- ask (Just size) "fst (1,g n n)"
    unless (limited == live) (fail "rejected a limit that the step meets")
    refused <- ask (Just (size-1)) "fst (1,g n n)"
    case map row (drop 1 (fromListV (sndV refused))) of
      (85,fewest):_ | decodeText fewest == show size -> pure ()
      _ -> fail (diagnostic refused)
  suspended "shared decision" (sharingProgram "+1") "3"
    [("1","46"),("5","50"),("11","156")] (Just (replicate 3 "(2, 0, 4, 1)"))
  -- Equal expansions read different registers. A repeated operand must
  -- agree at every use.
  let shifted = take 1 (sharingProgram "+1") ++
        ["step ((s,n),_) = if n < 8 then (s,mix n s) else (s,mix s n + 100)"]
  suspended "renamed arguments" shifted "3"
    [("1","46"),("5","50"),("11","155")] (Just (replicate 3 "(2, 0, 4, 1)"))
  -- The instruction forecast skips a result that only the output uses, but
  -- not a loop whose result selects a path in the shared code.
  suspended "loop in shared code"
    ["fib n = if n < 2 then n else fib (n-1) + fib (n-2)",
     "f n s = if fib n > 4 then fib (s+3) + " ++ long "n" ++ " else " ++ long "n*s",
     "step ((s,n),_) = (s,f n s + f (n+1) s)"] "60"
    [("1","94"),("4","106"),("5","109")] Nothing
  -- Some loops go away if the function around them knows enough about
  -- their argument. Sharing must not hide that. It may only add the calls
  -- to the code that is still equal afterwards.
  let simplified name count cells program samples reports = do
        helpers name count program
        suspended name program cells samples (Just reports)
      results a b = [("[7]",a),("100",b)]
      steps = ["(1, 0, 5, 1)","(1, 0, 4, 1)"]
      list = ["upto 0 = []","upto n = n:upto (n-1)"]
  simplified "known size" 1 "60" (padded ++ ["step (_,(s,i)) = (s,f i + f s)"]) (results "98" "190")
    ["(3, 0, 5, 1)","(3, 0, 4, 1)"]
  simplified "known pair" 0 "60" (padded ++
    ["pair x y = PackFix [x,y]","step (_,(s,i)) = (s,f (pair i i) + f (pair i s))"]) (results "118" "394") steps
  simplified "count of a tree" 0 "60" (walk ++
    ["f a b = " ++ long "a+b","sum (PackFix []) = 0","sum (PackFix (x:xs)) = f (sum x) (sum (PackFix xs))",
     "step ((m,n),(s,i)) = (s,sum i + f m n)"]) (results "406" "4546")
    steps
  simplified "one count" 0 "400" (list ++
    ["count [] = 0","count (_:xs) = 1 + count xs","f xs = " ++ long "count xs",
     "g 0 a b = f a*f b + f a","g n a b = g (n-1) b a",
     "step ((s,n),_) = (s,g n (upto s) (upto n))"]) (results "2438" "6670")
    ["(49, 16, 15, 11)","(417, 200, 106, 103)"]
  -- The unused products disappear, and then count is a plain count.
  simplified "small after simplification" 0 "400" (list ++
    ["f q = fst (q+1," ++ intercalate "*" (replicate 40 "q") ++ ")",
     "count [] = 0","count (_:xs) = f (count xs)","g 0 xs = count xs*count xs","g n xs = g (n-1) xs",
     "step ((s,n),_) = (s,g 2 (upto n) + f s)"]) (results "67" "10003")
    ["(33, 16, 13, 9)","(309, 200, 104, 101)"]
  -- Only one of the recursive calls is used, and that makes it a count.
  simplified "redundant recursion" 1 "60"
    ["walk (PackFix []) = 0","walk (PackFix (x:xs)) = 1 + fst (walk x,walk x) + walk (PackFix xs)",
     "f t = " ++ long "walk t","step (_,(s,i)) = (s,f i + f s)"] (results "98" "190")
    ["(3, 0, 5, 1)","(3, 0, 4, 1)"]
  -- A known flag makes an expensive argument unnecessary. An assertion in
  -- one of the definitions doesn't make a difference.
  let flagged f g =
        ["fib n = if n < 2 then n else fib (n-1) + fib (n-2)","pick p = if fst p then 1 else snd p",
         "f p = " ++ f,"g p = " ++ g,"step ((s,n),_) = (s,f (True,fib n) + g (True,fib (n+1)))"]
      picks = long "pick p"
      asserted = long "assert (\\x -> x >= 0) (pick p)"
  simplified "unused argument" 1 "60" (flagged picks picks) [("20","90")] ["(3, 0, 4, 1)"]
  check "sharing ignores proofs" $ do
    let build f g = compile buildBundle (unlines (flagged f g)) >>= either fail pure . decodeBuild
    plain <- build picks picks
    forM_ [(asserted,picks),(picks,asserted),(asserted,asserted)] $ \(f,g) -> do
      checked <- build f g
      unless (plain == checked) (fail "an assertion changed the code")
  -- Nothing is known about these trees. The forecast has to count their
  -- nodes, since only the entry block has the sizes in its frame.
  let unknown = padded ++ [
        "grow 0 a b = (a,b)","grow n a b = case grow (n-1) b a of (x,y) -> (PackFix [x,y],x)",
        "step ((_,n),(s,i)) = (s,case grow 2 s i of (a,b) -> f a * f b)"]
  helpers "unknown size" 1 unknown
  suspended "unknown size" unknown "60" (results "3360" "22496")
    (Just ["(125, 8, 12, 8)","(861, 8, 11, 8)"])
  -- Equality of trees is a loop, although it looks like an operation.
  suspended "equality in a loop"
    ["go 0 x = same x x","go n x = go (n-1) x","step ((_,n),(s,i)) = (s,go n i)"] "60"
    (results "1" "1") (Just ["(37, 4, 5, 1)","(405, 3, 4, 1)"])
  -- A loop can only absorb its producer in the same function.
  check "sharing keeps fusion" $ do
    rows <- optimizations
      ["sum k a [] = a","sum k a (x:xs) = sum k (a*k+x) xs",
       "add n [] = []","add n (x:xs) = (x+n) : add n xs",
       "total xs = sum 1 0 xs*sum 2 1 xs + " ++ long "sum 3 2 xs*sum 5 3 xs",
       "step ((_,n),(s,_)) = (s,total (add n [1,2,3]) + total (add (n*n) [4,5,6]))"]
    unless (any ((==125) . fst) rows && take 1 rows == [(123,listV [N 0])]) (fail (show rows))
  -- Two shared levels give 4 + 9*walk i. The retained checkpoint
  -- still contains both pairs. Check projection order independently.
  let edited expr node =
        [ "pair x (PackFix xs) = PackFix (x:xs)"
        , "walk (PackFix []) = 0"
        , "walk (PackFix (x:xs)) = " ++ expr
        , "step (_, (s,i)) = let next = " ++ node ++ " in (next,walk next)" ]
      reverseOrder = edited "walk (PackFix xs) + 2 * walk x + 1"
  suspended "shared ordered fold"
    (edited "1 + 2 * walk x + walk (PackFix xs)" "let t = pair i i in pair t t") "24"
    [("8","76"),("[7]","139"),("[1,2,2]","121")]
    (Just ["(35, 3, 6, 3)","(35, 4, 10, 3)","(35, 7, 16, 3)"])
  suspended "left coefficient" (reverseOrder "pair i (PackFix [])") "16"
    [("[7]","31")] (Just ["(35, 4, 6, 2)"])
  suspended "right coefficient" (reverseOrder "pair (PackFix []) i") "16"
    [("[7]","16")] (Just ["(35, 4, 6, 2)"])
  suspended "nonlinear fold" (edited "walk x * walk (PackFix xs) + 1" "pair i i") "24"
    [("8","2"),("[7]","2"),("[1,2,2]","10")] Nothing
  -- Check serial limits with collection and the cumulative reserve
  -- against the no-GC host. Feeding a computed state to another call
  -- makes an incorrect result visible in the next instruction count.
  -- Run under exactly the forecast's limits for cells and stack.
  let composed name program = measured compile name (unlines (additive ++ program))
      measured build name source initial budget samples = check name $ do
        let (inputs,values,reports) = unzip3 samples
            args = ["--state",initial]
        rows <- mapM (either fail pure . parseVal) reports
        let limit i = show (maximum (1:map (\v -> spineLen (fstV (iterate sndV v !! i))) rows))
        step@(code :| defs) <- build nativeBundle source >>= decode
        clock :| helpers <- build forecastBundle source >>= decode
        linked code defs $ \execute -> do
          result <- execute (args ++ ["--stack",limit (1::Int),"--cells",limit 2]) (unlines inputs)
          unless (result == (ExitSuccess,unlines values,"")) (fail (name ++ show result))
        linked clock helpers $ \predict -> do
          let runForecast jobs = predict (args ++ ["--instructions",budget,"--jobs",jobs]) (unlines inputs)
          serial <- runForecast "1"
          unless (serial == (ExitSuccess,unlines reports,"")) (fail (name ++ show serial))
          (status,out,err) <- runForecast "2"
          unless (status == ExitSuccess && null err) (fail (name ++ show (status,out,err)))
          checkDispatch step initial inputs out
      accumulating update = ["go 0 x = x","go k x = " ++ update,"step ((s,n),_) = (go n s,g s)"]
  let mapped = ["spin 0 x = x", "spin n x = spin (n-1) (firstTree x)"]
      full make source = run (make "Root" [("Root",source)] libraryFiles)
      sample name program output report =
        measured full name (unlines program) "7" "16000" [("[1,2,3,4,5,6,7,8]",output,report)]
      count expr = mapped ++ ["step ((_,n),(s,i)) = (s,length (" ++ expr ++ "))"]
  sample "batchable map through helpers" (mapped ++
    ["transform n xs = map (spin n) xs", "measure xs = length xs",
     "step ((_,n),(s,i)) = (s,measure (transform n (forest i)))"]) "8" "(11, 0, 12, 1)"
  sample "branching map" (count "map (\\x -> if null (forest x) then x else spin n x) (forest i)")
    "8" "(11, 0, 12, 1)"
  sample "nested map" (mapped ++ ["total _ [] = 0",
    "total n (x:xs) = length (map (spin n) (forest x)) + total n xs",
    "step ((_,n),(s,i)) = (s,total n (forest i))"]) "36" "(71, 16, 12, 1)"
  sample "empty test" (mapped ++
    ["step ((_,n),(s,i)) = (s,if null (map (spin n) (forest i)) then 10 else 22)"])
    "22" "(1, 0, 12, 1)"
  sample "escaping map" (mapped ++
    ["step ((_,n),(s,i)) = let ys = map (spin n) (forest i) in (s,(length ys,ys))"])
    "(8, 8)" "(405, 24, 13, 2)"
  sample "count through append" (count "map (spin n) (append (map (spin n) (forest i)) (forest s))")
    "15" "(20, 0, 12, 1)"
  sample "changing suffix" ["replace [] ys = ys", "replace (x:xs) ys = x : replace xs []",
    "step (_, (s,i)) = (s,length (replace (forest i) (forest s)))"] "8" "(29, 16, 20, 9)"
  let elements = "map (\\x -> n + length (forest x)) (forest i)"
      reduction op = "step ((_,n),(s,i)) = (s," ++ op ++ " (" ++ elements ++ "))"
  sample "sum of map" [reduction "sum"] "388" "(63, 0, 12, 1)"
  measured full "ordered fused fold" (reduction "foldl (\\a x -> x-a) 2" ++ "\n") "7" "1000"
    [("0","2","(3, 0, 4, 1)"),("[1,2,3,4,5,6,7,8]","6","(63, 0, 12, 1)")]
  sample "branching element in a fold"
    ["step ((_,n),(s,i)) = (s,sum (map (\\x -> if null (forest x) then n else length (forest x)) (forest i)))"]
    "36" "(63, 0, 12, 1)"
  sample "fold inside recursion"
    ["go _ [] = 0", "go n (x:xs) = sum (map (\\y -> n+length (forest y)) (forest x)) + go n xs",
     "step ((_,n),(s,i)) = (s,go n (forest i))"] "1584" "(143, 24, 12, 1)"
  sample "fold and return mapped elements"
    ["step ((_,n),(s,i)) = let ys = " ++ elements ++ " in (s,(sum ys,ys))"]
    "[388, 45, 46, 47, 48, 49, 50, 51, 52]" "(89, 24, 21, 10)"
  let lengths = "map (\\x -> length (forest x)) (forest i)"
      timesTwo = "map (\\y -> n+y*2) (" ++ lengths ++ ")"
      output expr = "step ((_,n),(s,i)) = (s," ++ expr ++ ")"
  sample "two maps into sum" [output ("sum (" ++ timesTwo ++ ")")] "424" "(63, 0, 12, 1)"
  sample "composed batched map" [output timesTwo]
    "[46, 48, 50, 52, 54, 56, 58, 60]" "(79, 24, 20, 9)"
  sample "same mapper twice" ["double xs = map (\\x -> x*2) xs",
    output ("sum (double (double (" ++ lengths ++ ")))")] "144" "(63, 0, 12, 1)"
  sample "captured branching fold"
    [output ("foldl (\\a y -> if y < 4 then a+n else a*2+y) 3 (" ++ lengths ++ ")")]
    "4470" "(63, 0, 12, 1)"
  sample "call in fold update" ["spin 0 a = a", "spin n a = spin (n-1) (a+2)",
    output ("foldl (\\a x -> spin x a) 3 (" ++ lengths ++ ")")] "75" "(115, 0, 12, 1)"
  sample "fold observes remaining tail" ["peek a [] = a", "peek a (x:xs) = peek (a+x+length xs) xs",
    output ("peek 0 (" ++ lengths ++ ")")] "64" "(133, 16, 20, 9)"
  measured full "retain independent branching jobs" (unlines
    ["fib 0 = 1", "fib 1 = 1", "fib n = fib (n-1) + fib (n-2)",
     output "sum (map (\\x -> fib (length (forest x))) (forest i))"]) "7" "30000"
    [("[1,2,3,4,5,6,7,8]","87","(421, 28, 20, 9)")]
  let selected = "filter (\\x -> length (forest x) < 5) (forest i)"
      kept = "filter (\\x -> x < 5) (" ++ lengths ++ ")"
      conditional suffix = ["select n [] = []",
        "select n (x:xs) = if length (forest x) < n then " ++ suffix,
        output "sum (map (\\x -> length (forest x)) (select 4 (forest i)))"]
  measured full "filter before map and sum"
    (unlines [output ("sum (map (\\x -> n+length (forest x)) (" ++ selected ++ "))")]) "7" "16000"
    [("0","0","(3, 0, 4, 1)"),("[6,7]","0","(22, 0, 6, 1)"),
     ("[1,2,3]","33","(30, 0, 7, 1)"),("[1,2,3,4,5,6,7,8]","186","(81, 0, 12, 1)")]
  sample "ordered fold after two filters"
    [output ("foldl (\\a y -> a*2+y) 3 (filter (\\x -> 2 < x) (filter (\\x -> x < 7) (" ++ lengths ++ ")))")]
    "104" "(63, 0, 12, 1)"
  measured full "only accepted elements need frames" (unlines [output kept]) "7" "16000"
    [("[6,7]","0","(22, 0, 6, 1)"),("[1,2,3,4,5,6,7,8]","[1, 2, 3, 4]","(67, 8, 16, 5)")]
  sample "escaping filter" ["step (_, (s,i)) = let ys = " ++ kept ++ " in (s,(sum ys,ys))"]
    "[10, 1, 2, 3, 4]" "(73, 8, 17, 6)"
  sample "filtered count" [output ("length (" ++ selected ++ ")")] "4" "(63, 0, 12, 1)"
  sample "filtered count with seed" ["score [] = 7", "score (_:xs) = 3 + score xs",
    output ("score (" ++ selected ++ ")")] "19" "(63, 0, 12, 1)"
  sample "reject on true" (conditional "select n xs else x : select n xs")
    "30" "(103, 0, 12, 1)"
  sample "changing capture on rejection" (conditional "x : select n xs else select (n+3) xs")
    "25" "(114, 12, 18, 7)"
  sample "same filter with different captures" ["cut n xs = filter (\\x -> x < n) xs",
    output ("cut 4 (cut 7 (" ++ lengths ++ "))")] "[1, 2, 3]" "(66, 6, 15, 4)"
  let search name consumer = measured full name
        (unlines [output (consumer ++ " (" ++ lengths ++ ")")]) "7" "16000"
      eight = "[1,2,3,4,5,6,7,8]"
  search "first witness" "any (\\x -> 0 < x)"
    [("0","0","(3, 0, 4, 1)"),("[0,0,3]","1","(14, 0, 7, 1)"),
     ("[0,0]","0","(9, 0, 4, 1)"),(eight,"1","(6, 0, 12, 1)")]
  search "first counterexample" "all (\\x -> 0 < x)"
    [("0","1","(3, 0, 4, 1)"),("[1,0,3]","0","(9, 0, 7, 1)"),
     (eight,"1","(63, 0, 12, 1)")]
  search "find mapped element" "find (\\x -> 0 < x)"
    [("[0,0]","1","(9, 0, 4, 1)"),("[0,0,3]","(1, 3)","(14, 0, 8, 2)"),
     (eight,"(1, 1)","(6, 0, 13, 2)")]
  search "optional head" "headMaybe"
    [("0","1","(2, 0, 4, 1)"),("[0,0]","(1, 0)","(4, 0, 5, 2)")]
  sample "checked head" [output "head (map (\\x -> length (forest x)) (i:forest i))"]
    "8" "(12, 0, 13, 2)"
  sample "first filtered value" [output ("headMaybe (filter (\\y -> 2 < y) (" ++ lengths ++ "))")]
    "(1, 3)" "(17, 0, 13, 2)"
  sample "escaping search input" ["step (_, (s,i)) = let ys = " ++ lengths ++
    " in (s,(find (\\x -> 0 < x) ys,ys))"] "[(1, 1), 1, 2, 3, 4, 5, 6, 7, 8]" "(81, 16, 22, 11)"
  sample "changing search parameter" ["seek _ [] = 0",
    "seek k (x:xs) = if k < x then x else seek (k-1) xs",
    output ("seek 6 (" ++ lengths ++ ")")] "4" "(84, 16, 20, 9)"
  sample "early exit before expensive suffix"
    ["fib 0 = 1", "fib 1 = 1", "fib n = fib (n-1) + fib (n-2)",
     output "any (\\x -> 0 < x) (map (\\x -> fib (length (forest x))) (forest i))"]
    "1" "(8, 0, 12, 1)"
  sample "search in recursive caller" ["go [] = 0",
    "go (x:xs) = (if any (\\y -> y < 1) (map (\\y -> length (forest y)) (forest x)) then 1 else 0) + go xs",
    output "go (forest i)"] "8" "(51, 16, 12, 1)"
  let sizes = "(" ++ lengths ++ ")"
      prefix name expr = measured full name (unlines [output expr]) "7" "16000"
      limited = "take 3 " ++ sizes
      belowFour = "takeWhile (\\x -> x < 4) " ++ sizes
      aboveTwo xs = "filter (\\x -> 2 < x) (" ++ xs ++ ")"
  prefix "sum bounded input" ("sum (" ++ limited ++ ")")
    [("0","0","(3, 0, 4, 1)"),("[1]","1","(7, 0, 5, 1)"),(eight,"6","(18, 0, 12, 1)")]
  prefix "first failed predicate" ("sum (" ++ belowFour ++ ")")
    [("0","0","(3, 0, 4, 1)"),("[4,1,2,3]","0","(9, 0, 8, 1)"),(eight,"6","(24, 0, 12, 1)")]
  sample "filter before take" [output ("take 2 (" ++ aboveTwo lengths ++ ")")]
    "[3, 4]" "(27, 4, 14, 3)"
  sample "filter after take" [output (aboveTwo ("take 2 " ++ sizes))]
    "0" "(12, 0, 12, 1)"
  sample "two independent quotas"
    [output ("foldl (\\a x -> a*2+x) 3 (take 2 (" ++ aboveTwo ("take 5 " ++ sizes) ++ "))")]
    "22" "(25, 0, 12, 1)"
  sample "zero quota before expensive filter"
    [output ("sum (take 0 (filter (\\x -> 9 < x) " ++ sizes ++ "))")] "0" "(3, 0, 12, 1)"
  sample "search exhausted by prefix" [output ("find (\\x -> 4 < x) (" ++ belowFour ++ ")")]
    "1" "(24, 0, 12, 1)"
  sample "prefix count" [output "length (takeWhile (\\x -> length (forest x) < 4) (forest i))"]
    "3" "(24, 0, 12, 1)"
  sample "materialized prefix" [output belowFour] "[1, 2, 3]" "(27, 6, 15, 4)"
  sample "shared prefix" ["step (_, (s,i)) = let xs = " ++ limited ++ " in (s,(sum xs,xs))"]
    "[6, 1, 2, 3]" "(26, 6, 16, 5)"
  sample "non-unit decrease" ["stride 0 _ = []", "stride _ [] = []",
    "stride n (x:xs) = x : stride (n-2) xs", output ("sum (stride 3 " ++ sizes ++ ")")]
    "3" "(89, 16, 22, 11)"
  sample "bounded branching work"
    ["fib 0 = 1", "fib 1 = 1", "fib n = fib (n-1) + fib (n-2)",
     output "sum (take 1 (map (\\x -> fib (length (forest x))) (forest i)))"]
    "1" "(9, 0, 12, 1)"
  let afterTwo = "drop 2 " ++ sizes
      afterSmall = "dropWhile (\\x -> x < 3) " ++ sizes
  prefix "sum slice" ("sum (take 3 (" ++ afterTwo ++ "))")
    [("0","0","(3, 0, 4, 1)"),("[1,2]","0","(5, 0, 6, 1)"),(eight,"12","(26, 0, 12, 1)")]
  sample "predicate slice" [output ("sum (take 3 (" ++ afterSmall ++ "))")]
    "12" "(33, 0, 12, 1)"
  prefix "return predicate slice" ("take 4 (" ++ afterSmall ++ ")")
    [("[1,2]","0","(12, 0, 6, 1)"),("[1,2,3,1,2,4,5]","[3, 1, 2, 4]","(38, 8, 15, 5)")]
  prefix "first retained element rejected downstream"
    ("take 2 (filter (\\x -> x < 3) (" ++ afterSmall ++ "))")
    [("[1,2,3,1,2,4,5]","[1, 2]","(29, 4, 13, 3)")]
  sample "independent predicate flags"
    ["cut n xs = dropWhile (\\x -> x < n) xs", output ("take 3 (cut 4 (cut 2 " ++ sizes ++ "))")]
    "[4, 5, 6]" "(45, 6, 15, 4)"
  sample "predicate stops after first failure"
    [output "length (dropWhile (\\x -> length (forest x) < 3) (forest i))"]
    "6" "(23, 0, 12, 1)"
  sample "filter before slice" [output ("take 2 (drop 2 (" ++ aboveTwo lengths ++ "))")]
    "[5, 6]" "(44, 4, 14, 3)"
  sample "preserve shared suffix" [output "drop 2 (drop 1 (forest i))"]
    "[4, 5, 6, 7, 8]" "(8, 0, 12, 1)"
  sample "skip inside quota" [output ("sum (drop 2 (take 4 " ++ sizes ++ "))")]
    "7" "(18, 0, 12, 1)"
  measured full "discard expensive ends" (unlines
    ["fib 0 = 1", "fib 1 = 1", "fib n = fib (n-1) + fib (n-2)",
     output "sum (take 1 (drop 2 (map (\\x -> fib (length (forest x))) (forest i))))"])
    "7" "1000" [("[50000,50000,1,50000]","1","(11, 0, 8, 1)")]
  sample "skip by two" ["jump 0 xs = xs", "jump _ [] = []", "jump n (_:xs) = jump (n-2) xs",
    output ("sum (jump 3 " ++ sizes ++ ")")] "33" "(91, 16, 20, 9)"
  sample "omit failing element" ["pick [] = []", "pick (x:xs) = if x < 3 then pick xs else xs",
    output ("sum (pick " ++ sizes ++ ")")] "30" "(90, 16, 20, 9)"
  let paired name program = measured full name (unlines program) "[2,5,1,4]" "16000"
      both name expr value report =
        paired name [output expr] [("[1,2,3,4,5,6,7,8]",value,report)]
      dot = output "sum (zipWith (\\x y -> length (forest x) * length (forest y)) (forest s) (forest i))"
      zipped = "(zip (forest s) (forest i))"
  paired "stop at either empty input" [dot]
    [("0","0","(3, 0, 8, 1)"),("[3,1]","11","(24, 0, 10, 1)"),
     ("[1,2,3,4]","31","(45, 0, 12, 1)"),("[1,2,3,4,5,6,7,8]","31","(45, 0, 16, 1)")]
  measured full "empty left input" (unlines [dot]) "0" "16000" [("[3,1]","0","[3, 0, 4]")]
  both "project both fields without constructing pairs"
    ("foldl (\\a p -> a + length (forest (fst p)) * length (forest (snd p))) 0 " ++ zipped)
    "31" "(45, 0, 16, 1)"
  both "paired length" ("length " ++ zipped) "4" "(7, 0, 16, 1)"
  both "paired capture"
    "sum (zipWith (\\x y -> length (forest x) * n + length (forest y)) (forest s) (forest i))"
    "538" "(45, 0, 16, 1)"
  both "advance both inputs on rejection"
    ("take 2 (filter (\\p -> length (forest (fst p)) < 5) " ++ zipped ++ ")")
    "[(2, 1), (1, 3)]" "(22, 4, 21, 6)"
  paired "shared pairs" ["step (_, (s,i)) = let pairs = " ++ zipped ++ " in (s,(pairs,length pairs))"]
    [("[1,2,3,4,5,6,7,8]","([(2, 1), (5, 2), (1, 3), (4, 4)], 4)","(17, 12, 25, 10)")]
  paired "second cursor stays put"
    ["stay [] _ = []", "stay _ [] = []", "stay (x:xs) (y:ys) = (x,y) : stay xs (y:ys)",
     output "length (stay (forest s) (forest i))"] [("[3,1]","4","(17, 12, 22, 13)")]
  let fromMaps expr = ["step (_, (s,i)) =",
        "  let sizes xs = map (\\x -> length (forest x)) xs",
        "  in (s," ++ expr ++ ")"]
      mappedDot = fromMaps "sum (zipWith (\\x y -> x*y) (sizes (forest s)) (sizes (forest i)))"
      mappedZip = "zip (sizes (forest s)) (sizes (forest i))"
      sameMapper = ["step (_, (s,i)) =",
        "  let change xs = map (\\x -> PackFix [x]) xs",
        "      pair xs ys = zip xs ys",
        "  in if null (forest s) then (s,pair (change (forest i)) (forest i))",
        "     else (s,pair (forest s) (change (forest i)))"]
      longInput = "[1,2,3,4,5,6,7,8]"
  paired "dot product through two maps" mappedDot
    [("0","0","(3, 0, 8, 1)"),("[3,1]","11","(24, 0, 10, 1)"),
     (longInput,"31","(45, 0, 16, 1)")]
  paired "collect mapped pairs" (fromMaps mappedZip)
    [(longInput,"[(2, 1), (5, 2), (1, 3), (4, 4)]","(49, 12, 24, 9)")]
  paired "search mapped pairs" (fromMaps ("find (\\p -> fst p < snd p) (" ++ mappedZip ++ ")"))
    [(longInput,"(1, 1, 3)","(31, 0, 20, 5)")]
  paired "keep captures on the correct side" ["step ((_,n),(s,i)) =",
    "  let a = map (\\x -> length (forest x) + n) (forest s)",
    "      b = map (\\x -> length (forest x) + 2) (forest i)",
    "  in (s,take 2 (drop 1 (zipWith (\\x y -> x-y) a b)))"]
    [(longInput,"[45, 40]","(27, 4, 18, 3)")]
  measured full "map first slot" (unlines sameMapper) "0" "16000"
    [("[3,1]","[((3, 0), 3), ((1, 0), 1)]","(7, 6, 11, 7)")]
  paired "map second slot" sameMapper [("[3,1]","[[2, 3], [5, 1]]","(7, 6, 16, 7)")]
  paired "shared map feeds both slots" ["step (_, (s,i)) =",
    "  let a = map (\\x -> length (forest x)) (forest i)", "  in (s,zip a a)"]
    [("[3,1]","[(3, 3), (1, 1)]","(23, 6, 16, 7)")]
  paired "left rejection preserves the right input" ["step (_, (s,i)) =",
    "  let a = filter (\\x -> 2 < length (forest x)) (forest s)",
    "      b = map (\\x -> length (forest x)) (forest i)", "  in (s,zip a b)"]
    [(longInput,"[(5, 1), (4, 2)]","(36, 6, 20, 5)")]
  paired "three cursors" ["step (_, (s,i)) =",
    "  let a = zip (forest s) (forest i)", "  in (s,length (zip a (forest i)))"]
    [(longInput,"4","(7, 0, 16, 1)")]
  let filtered expr = ["step (_, (s,i)) =",
        "  let a = filter (\\x -> 2 < length (forest x)) (forest s)",
        "      b = filter (\\x -> 3 < length (forest x)) (forest i)",
        "  in (s," ++ expr ++ ")"]
      onPairs name expr value report =
        paired name (filtered expr) [(longInput,value,report)]
  paired "independent filtered cursors" (filtered "zip a b")
    [("0","0","(3, 0, 8, 1)"),("[1,2,3]","0","(30, 0, 11, 1)"),
     ("[4,0,5]","[(5, 4), (4, 5)]","(45, 6, 15, 5)"),
     (longInput,"[(5, 4), (4, 5)]","(57, 6, 20, 5)")]
  -- The first predicate visits 120 links only once across three retries.
  measured full "hold accepted head" (unlines (filtered "zip a b")) "[120]" "16000"
    [(longInput,"((120, 4), 0)","(148, 3, 15, 3)")]
  onPairs "fold filtered pairs"
    "sum (zipWith (\\x y -> length (forest x)*length (forest y)) a b)" "40" "(81, 0, 16, 1)"
  onPairs "quota counts only completed pairs" "take 1 (zip a b)" "((5, 4), 0)" "(38, 2, 18, 3)"
  onPairs "search filtered pairs"
    "find (\\p -> length (forest (fst p)) < length (forest (snd p))) (zip a b)"
    "(1, 4, 5)" "(80, 0, 19, 4)"
  onPairs "count filtered pairs" "length (zip a b)" "2" "(55, 0, 16, 1)"
  onPairs "reject whole pair after input retries"
    "filter (\\p -> length (forest (fst p)) < 5) (zip a b)" "((4, 5), 0)" "(69, 2, 19, 4)"
  paired "hold two accepted heads while a third cursor retries"
    ["step (_, (s,i)) =",
     "  let a = filter (\\x -> 2 < length (forest x)) (forest s)",
     "      b = filter (\\x -> 3 < length (forest x)) (forest i)",
     "      c = filter (\\x -> length (forest x) < 3) (forest i)",
     "  in (s,zip (zip a b) c)"]
    [(longInput,"[((5, 4), 1), ((4, 5), 2)]","(64, 8, 22, 7)"),
     ("[4,5,6,7,8,0,1]","[((5, 4), 0), ((4, 5), 1)]","(92, 8, 21, 7)")]
  let cursorInputs left right expr =
        ["step (_, (s,i)) =",
         "  let sizes xs = map (\\x -> length (forest x)) xs",
         "      a = " ++ left, "      b = " ++ right, "  in (s," ++ expr ++ ")"]
      leftSizes = "filter (\\x -> 2 < x) (sizes (forest s))"
      rightSizes = "filter (\\x -> 3 < x) (sizes (forest i))"
      mappedInputs = cursorInputs leftSizes rightSizes
      late = "[0,0,0,0,8,8]"
  paired "map before both filters" (mappedInputs "zip a b")
    [(longInput,"[(5, 4), (4, 5)]","(57, 6, 20, 5)"),(late,"[(5, 8), (4, 8)]","(61, 6, 18, 5)")]
  measured full "retain a computed value across retries" (unlines (mappedInputs "zip a b")) "[120]" "16000"
    [(longInput,"((120, 4), 0)","(148, 3, 15, 3)")]
  paired "fold after two input pipelines" (mappedInputs "sum (zipWith (\\x y -> x*y) a b)")
    [(longInput,"40","(55, 0, 16, 1)")]
  paired "stop after a complete row" (mappedInputs "take 1 (zip a b)")
    [(longInput,"((5, 4), 0)","(38, 2, 18, 3)")]
  paired "input quota before and after filtering"
    (cursorInputs ("take 2 (" ++ leftSizes ++ ")") "filter (\\x -> 3 < x) (take 4 (sizes (forest i)))" "zip a b")
    [(longInput,"((5, 4), 0)","(38, 3, 18, 3)"),(late,"0","(27, 0, 14, 1)")]
  paired "hold the last element of an input quota"
    (cursorInputs "filter (\\x -> 2 < x) (take 2 (sizes (forest s)))" ("take 1 (" ++ rightSizes ++ ")") "zip a b")
    [(late,"((5, 8), 0)","(39, 3, 16, 3)")]
  paired "independent slices"
    (cursorInputs "dropWhile (\\x -> x < 3) (sizes (forest s))"
      "takeWhile (\\x -> x < 6) (drop 2 (sizes (forest i)))" "zip a b")
    [(longInput,"[(5, 3), (1, 4), (4, 5)]","(50, 9, 22, 7)")]
  paired "commit a slice flag on local rejection"
    (cursorInputs "filter (\\x -> x < 5) (dropWhile (\\x -> x < 3) (sizes (forest s)))"
      "filter (\\x -> 1 < x) (dropWhile (\\x -> x < 4) (sizes (forest i)))" "take 2 (zip a b)")
    [(longInput,"[(1, 4), (4, 5)]","(57, 4, 20, 5)")]
  paired "map between input predicates"
    (cursorInputs "filter (\\x -> x < 5) (map (\\x -> x+1) (filter (\\x -> 1 < x) (sizes (forest s))))"
      "drop 1 (filter (\\x -> 2 < x) (sizes (forest i)))" "zip a b")
    [(longInput,"((3, 4), 0)","(49, 3, 18, 3)")]
  -- A pair (0,n) prints as n+1. A computed zero is a ready value.
  paired "hold zero across input retries"
    (cursorInputs "filter (\\x -> x < 3) (map (\\x -> x-2) (sizes (forest s)))" rightSizes "zip a b")
    [(longInput,"[5, 6, (2, 6)]","(66, 9, 20, 5)")]
  paired "resume a value computed by a decision"
    ["step (_, (s,i)) =",
     "  let sizes xs = map (\\x -> if null (forest x) then 7 else length (forest x)) xs",
     "      a = " ++ leftSizes, "      b = " ++ rightSizes, "  in (s,zip a b)"]
    [(longInput,"[(5, 4), (4, 5)]","(57, 6, 20, 5)")]
  paired "empty quota stops both inputs"
    ["step (_, (s,i)) =",
     "  let a = take 0 (filter (\\x -> 0 < length (forest x)) (forest s))",
     "      b = filter (\\x -> 1 < length (forest x)) (forest i)", "  in (s,zip a b)"]
    [(longInput,"0","(3, 0, 16, 1)")]
  paired "resume two computed values"
    ["step (_, (s,i)) =",
     "  let sizes xs = map (\\x -> length (forest x)) xs",
     "      a = " ++ leftSizes, "      b = " ++ rightSizes,
     "      c = filter (\\x -> x < 3) (sizes (forest i))",
     "  in (s,zip (zip a b) c)"]
    [("[4,5,6,7,8,0,1]","[((5, 4), 0), ((4, 5), 1)]","(92, 8, 21, 7)")]
  -- The two definitions precede both uses. A rewrite of one use must
  -- neither discard the other nor make its arguments appear shared.
  let interleaved producer consumer = ["step (_, (s,i)) =",
        "  let produce xs = " ++ producer,
        "      a = produce (forest s)", "      b = produce (forest i)",
        "      c = " ++ consumer ++ " a", "      d = " ++ consumer ++ " b",
        "  in (s,(c,d))"]
      oneMap result = ["step ((_,n),(s,i)) =",
        "  let ys = map (\\x -> length (forest x)) (forest i)", "  in (s," ++ result ++ ")"]
  paired "interleaved maps and folds"
    (interleaved "map (\\x -> length (forest x)) xs" "sum")
    [(longInput,"(12, 36)","(89, 0, 17, 2)")]
  paired "interleaved filters and counts"
    (interleaved "filter (\\x -> 2 < length (forest x)) xs" "length")
    [(longInput,"(2, 6)","(89, 0, 17, 2)")]
  paired "redirect both inputs through a later capture"
    ["step ((_,n),(s,i)) =",
     "  let sizes xs = map (\\x -> length (forest x)) xs",
     "      a = sizes (forest s)", "      b = sizes (forest i)",
     "      c = filter (\\x -> x < 5) a", "      d = filter (\\y -> 2 < y) b",
     "      k = length (forest s) + n", "      z = zipWith (\\x y -> x*y+k) c d",
     "  in (s,sum z)"]
    [(longInput,"174","(60, 0, 16, 1)")]
  paired "consumer captures a decision result"
    ["step ((_,n),(s,i)) =",
     "  let a = map (\\x -> length (forest x)) (forest s)",
     "      b = map (\\x -> length (forest x)) (forest i)",
     "      k = if n < 6 then 2 else length (forest s)",
     "  in (s,sum (zipWith (\\x y -> k+x*y) a b))"]
    [("[1]","4","(11, 0, 9, 1)"),(longInput,"47","(51, 0, 16, 1)")]
  paired "one use inside an arm" (oneMap "if n < 5 then 9 else sum ys")
    [("[1]","9","(1, 0, 9, 1)"),(longInput,"36","(63, 0, 16, 1)")]
  paired "projection under two checks"
    ["step ((_,n),(s,i)) =", "  let xs = forest i",
     "      ys = map (\\x -> length (forest x)) xs",
     "  in (s,if null xs then 0 else if n < 6 then 9 else head ys)"]
    [("0","0","(1, 0, 8, 1)"),("[1]","9","(1, 0, 9, 1)"),(longInput,"1","(5, 0, 16, 1)")]
  paired "keep a producer shared by opposite arms"
    (oneMap "if n < 5 then sum ys else foldl (\\a y -> a*2+y) 0 ys")
    [("[1]","1","(12, 2, 10, 2)"),(longInput,"502","(89, 16, 24, 9)")]
  paired "keep a producer shared by an arm and the continuation"
    ["step ((_,n),(s,i)) =", "  let ys = map (\\x -> length (forest x)) (forest i)",
     "      a = if n < 5 then sum ys else 9", "  in (s,(a,sum ys))"]
    [("[1]","(1, 1)","(15, 2, 11, 3)"),(longInput,"(9, 36)","(89, 16, 25, 10)")]
  paired "a branch yield keeps the original list"
    ["step ((_,n),(s,i)) =", "  let ys = map (\\x -> length (forest x)) (forest i)",
     "      zs = if n < 6 then ys else []", "  in (s,(zs,sum ys))"]
    [("[1]","((1, 0), 1)","(12, 2, 11, 3)"),(longInput,"37","(89, 16, 24, 9)")]
  paired "a test on the filtered list keeps the original list"
    ["step (_, (s,i)) =", "  let ys = filter (\\x -> 3 < length (forest x)) (forest i)",
     "  in (s,if null ys then 9 else length ys)"]
    [("[1]","9","(7, 0, 9, 1)"),(longInput,"5","(75, 10, 21, 6)")]
  paired "two redirected uses still share their input"
    ["step (_, (s,i)) =", "  let ys = map (\\x -> length (forest x)) (forest i)",
     "      a = filter (\\x -> x < 5) ys", "      b = filter (\\x -> 2 < x) ys",
     "  in (s,zip a b)"]
    [(longInput,"[(1, 3), (2, 4), (3, 5), (4, 6)]","(95, 16, 32, 17)")]
  let selectedResult defs result = defs ++
        ["step (_, (s,i)) =", "  let n = length (forest i)", "  in (s," ++ result ++ ")"]
      expensive = ["fib 0 = 1","fib 1 = 1","fib n = fib (n-1) + fib (n-2)"]
      stats = expensive ++ ["stats 0 = (0,1)",
        "stats n = let p = stats (n-1) in (fst p+1,snd p+fib n)"]
      wrapped = stats ++ ["wrap 0 n = stats n","wrap k n = wrap (k-1) n"]
      chainDefs = wrapped ++ ["outer 0 n = wrap 1 n","outer k n = outer (k-1) n"]
  paired "forward demand through two recursive wrappers"
    (selectedResult chainDefs "fst (outer 2 n)")
    [("0","0","(12, 0, 8, 1)"),(longInput,"8","(36, 1, 16, 1)")]
  paired "retain a whole result alongside a compact chain"
    (selectedResult chainDefs "(fst (outer 1 n),outer 2 n)")
    [("[1,2,3,4]","(4, 4, 12)","(76, 8, 17, 6)")]
  paired "select different fields in caller and callee"
    (selectedResult (stats ++ ["wrap 0 n = let p = stats n in (snd p,fst p+2)",
                               "wrap k n = wrap (k-1) n"]) "snd (wrap 2 n)")
    [(longInput,"10","(33, 1, 16, 1)")]
  paired "forward a decision to different callees"
    (wrapped ++ ["step (_, (s,i)) =", "  let n = length (forest i)",
                 "      p = if n < 3 then stats n else wrap 2 (n+1)", "  in (s,fst p)"])
    [("0","0","(5, 0, 8, 1)"),(longInput,"9","(35, 1, 16, 1)")]
  paired "discard work in both arms of a local choice"
    (selectedResult (expensive ++ ["stats n = if n < 3 then (n+1,fib n) else (n+2,fib (n+1))"])
      "fst (stats n)")
    [("0","1","(3, 0, 8, 1)"),(longInput,"10","(11, 0, 16, 1)")]
  paired "discard an independent recursive field" (selectedResult stats "fst (stats n)")
    [("0","0","(5, 0, 8, 1)"),(longInput,"8","(29, 1, 16, 1)")]
  paired "two layouts alongside the original routine"
    (selectedResult stats "(fst (stats n),fst (stats (n+1)),snd (stats n),stats n)")
    [("[1,2,3,4]","(4, 5, 12, 4, 12)","(121, 8, 19, 8)")]
  paired "retain sibling used by recursive update"
    (selectedResult ["stats 0 = (0,1)","stats n = let p = stats (n-1) in (fst p+snd p,snd p+1)"]
      "fst (stats n)")
    [(longInput,"36","(29, 1, 24, 9)")]
  paired "join nested demands across arms"
    ["stats 0 = ((0,1),(2,3))", "stats n = let p = stats (n-1) in " ++
      "((fst (fst p)+1,snd (fst p)+2),(fst (snd p)+3,snd (snd p)+4))",
     "step (_, (s,i)) =", "  let n = length (forest i)", "      p = stats n",
     "  in (s,if n < 3 then fst (fst p) else snd (snd p))"]
    [("0","0","(5, 0, 8, 1)"),(longInput,"35","(29, 1, 24, 9)")]
  paired "forward compact tail results"
    (selectedResult ["go 0 a b = (a,b)","go n a b = go (n-1) (a+1) (b*2)"] "fst (go n 1 2)")
    [("0","1","(5, 0, 8, 1)"),(longInput,"9","(21, 0, 16, 1)")]
  let argumentCase name defs result =
        paired name (selectedResult (expensive ++ defs) result)
      forwardedPair = ["use 0 p = fst p","use k p = use (k-1) p"]
  argumentCase "forward a selected argument through two routines"
    (forwardedPair ++ ["outer 0 p = use 2 p","outer k p = outer (k-1) p"])
    "outer 2 (n+1,fib n)" [(longInput,"9","(19, 0, 16, 1)")]
  argumentCase "pack two paths of a nested argument"
    ["use 0 p = fst p + fst (snd p)","use k p = use (k-1) p"]
    "use 2 (n+1,(n+2,fib n))" [(longInput,"19","(15, 0, 17, 2)")]
  argumentCase "discover a field needed by a recursive update"
    ["use 0 p q = fst p","use k p q = use (k-1) (fst p+snd q,snd p) q"]
    "use 2 (n+1,fib n) (fib (n+1),n+2)" [(longInput,"29","(15, 0, 16, 1)")]
  argumentCase "retain both fields across a recursive swap"
    ["use 0 p q = fst p + snd q","use k p q = use (k-1) q p"]
    "use 1 (n+1,fib n) (fib (n+1),n+2)" [("[1,2,3,4]","13","(58, 8, 14, 3)")]
  argumentCase "narrow a recursive argument built by a decision"
    ["use 0 p = fst p","use k p = use (k-1) (if k < 2 then (fst p+1,snd p) else (fst p+3,snd p))"]
    "use 2 (n+1,fib n)" [(longInput,"13","(15, 0, 16, 1)")]
  argumentCase "select arguments after result specialization"
    ["use 0 p = (fst p+1,snd p+2)","use k p = use (k-1) p"]
    "fst (use 2 (n+1,fib n))" [(longInput,"10","(15, 0, 16, 1)")]
  let producer = ["stats 0 = (1,1)","stats k = let p = stats (k-1) in (fst p+1,snd p+fib k)"]
      changePair = ["change 0 p = (fst p+2,snd p+1)","change k p = change (k-1) p"]
      pipeline = producer ++ forwardedPair
  argumentCase "consumer narrows producer result" pipeline "use 2 (stats n)"
    [("0","1","(9, 0, 8, 1)"),(longInput,"9","(33, 1, 16, 1)")]
  argumentCase "narrow the producer of a recursive argument"
    (producer ++ ["use 0 p = fst p","use k p = use (k-1) (stats (fst p))"])
    "use 1 (n,0)" [("0","1","(8, 0, 8, 1)"),(longInput,"9","(32, 1, 16, 1)")]
  argumentCase "propagate through two intermediate calls" (pipeline ++ changePair)
    "use 2 (change 1 (change 2 (stats n)))" [(longInput,"13","(40, 1, 16, 1)")]
  let changes = iterate (\x -> "change 1 (" ++ x ++ ")") "stats n"
  argumentCase "reach the producer through twelve pending calls" (pipeline ++ changePair)
    ("use 2 (" ++ changes !! 12 ++ ")") [(longInput,"33","(69, 1, 16, 1)")]
  argumentCase "reach the producer through 128 pending calls" (pipeline ++ changePair)
    ("use 2 (" ++ changes !! 128 ++ ")") [(longInput,"265","(417, 1, 16, 1)")]
  -- One arm returns a value that exists already. Building a smaller copy
  -- of it to match the pair in the other arm would only cost cells.
  argumentCase "keep an existing value whole at a decision"
    ["build 0 n = (n,(n+1,n+2))","build k n = let p = build (k-1) n in (snd (snd p),(fst p,fst (snd p)))"]
    "let p = if n < 3 then (n,(n+3,n+4)) else build 1 n in (fst p,snd (snd p),snd (snd p))"
    [(longInput,"(10, 9, 9)","(15, 1, 22, 7)")]
  -- Each stage is also used whole. Keep the retained code and caller
  -- identical while varying how much work specialization can remove.
  let stages = [("stage" ++ show i,show (i+1)) | i <- [0..3 :: Int]]
      stageWith width second (f,c) =
        [f ++ " 0 p = (fst p" ++ concat (replicate width ("+" ++ c)) ++
         "," ++ second ++ ")",
         f ++ " k p = " ++ f ++ " (k-1) p"]
      stageDefs width dropped = stageWith width ("snd p" ++ concat (replicate dropped "+1"))
      calls (f,_) = ["use 2 (" ++ f ++ " 1 (n+1,n+2))", f ++ " 2 (n+3,n+4)"]
      batchCase name dropped value cost = argumentCase name
        (forwardedPair ++ concatMap (stageDefs 20 dropped) stages)
        ("(" ++ intercalate "," (concatMap calls stages) ++ ")") [(longInput,value,cost)]
  batchCase "select a field from each of four stages" 0
    "(29, (31, 12), 49, (51, 12), 69, (71, 12), 89, 91, 12)" "(55, 0, 31, 16)"
  batchCase "drop the work behind a field in each stage" 20
    "(29, (31, 32), 49, (51, 32), 69, (71, 32), 89, 91, 32)" "(55, 0, 31, 16)"
  let prefix = take 3 stages
      wrapper = ["wrap 0 p = change 1 p",
                 "wrap k p = wrap (k-1) (fst p" ++ concat (replicate 48 "+1") ++ ",snd p)"]
      stageCalls = concatMap calls prefix
      producerCall = "use 2 (stats n)"
      ordered name terms expected = argumentCase name
        (pipeline ++ concatMap (stageDefs 23 0) prefix)
        ("(" ++ intercalate "," terms ++ ")") [(longInput,expected,"(66, 1, 28, 13)")]
  ordered "keep a producer that eliminates a recursive call" (producerCall : stageCalls)
    "(9, 32, (34, 12), 55, (57, 12), 78, 80, 12)"
  ordered "select the same fields in any order" (stageCalls ++ [producerCall])
    "(32, (34, 12), 55, (57, 12), 78, (80, 12), 9)"
  -- Dropped fields can also contain calls.
  let pricedStages = concat (zipWith (\width -> stageWith width "cheap 1 (snd p)") [24,23,23] prefix)
      competing name update terms expected = argumentCase name
        (pipeline ++ ["cheap 0 x = x","cheap k x = " ++ update] ++ pricedStages)
        ("(" ++ intercalate "," terms ++ ")") [(longInput,expected,"(75, 1, 28, 13)")]
      linearCall = "cheap (k-1) (x*2)"
      late = stageCalls ++ [producerCall]
      lateResult = "(33, (35, 24), 55, (57, 24), 78, (80, 24), 9)"
  competing "drop calls in three stages and a producer" linearCall (producerCall : stageCalls)
    "(9, 33, (35, 24), 55, (57, 24), 78, 80, 24)"
  competing "drop the same calls in any order" linearCall late lateResult
  competing "drop calls in opposite arms"
    ("if x < 3 then cheap (k-1) (x+2) else " ++ linearCall) late lateResult
  let shared name extra value cost = argumentCase name
        (pipeline ++ concatMap (stageDefs 24 0) prefix)
        ("(" ++ intercalate "," (stageCalls ++ extra) ++ ")") [(longInput,value,cost)]
  shared "narrow both arms of a choice"
    ["use 2 (if n < 4 then stats n else stats (n+1))"]
    "(33, (35, 12), 57, (59, 12), 81, (83, 12), 10)" "(68, 1, 28, 13)"
  shared "share a producer between two consumers"
    [producerCall,"use 1 (stats (n+2))"]
    "(33, (35, 12), 57, (59, 12), 81, (83, 12), 9, 11)" "(91, 1, 29, 14)"
  argumentCase "share a helper with a wrapper that needs it"
    (pipeline ++ concatMap (stageDefs 20 0) prefix ++ changePair ++ wrapper)
    ("(" ++ intercalate "," (concatMap calls prefix) ++
     ",use 2 (wrap 1 (n,3)),use 2 (change 1 (n+5,4)),use 2 (stats n))")
    [(longInput,"(29, (31, 12), 49, (51, 12), 69, (71, 12), 58, 15, 9)","(83, 1, 30, 15)")]
  argumentCase "compose two selections on a nested argument"
    (forwardedPair ++ changePair ++
     ["outer 0 p = use 2 (change 1 (fst (fst p),snd (snd p)))",
      "outer k p = outer (k-1) p"])
    "outer 2 ((n+1,fib n),(fib n,fib (n+1)))" [(longInput,"11","(22, 0, 16, 1)")]
  argumentCase "finish generated dependencies before their wrapper"
    (pipeline ++ changePair ++ ["wrap 0 p = change 1 p","wrap k p = wrap (k-1) p"])
    "use 2 (wrap 2 (stats n))" [(longInput,"11","(40, 1, 16, 1)")]
  argumentCase "share a completed producer between sibling callers"
    (pipeline ++ changePair ++
     ["a 0 n = use 2 (change 1 (stats n))","a k n = a (k-1) n",
      "b 0 n = use 3 (change 2 (stats n))","b k n = b (k-1) n"])
    "(a 1 n,b 2 (n+1))" [(longInput,"(11, 12)","(72, 1, 17, 2)")]
  argumentCase "adapt a pair to a shared scalar specialization"
    (forwardedPair ++ changePair) "(fst (change 1 (n+1,fib n)),use 2 (change 1 (n+2,fib n)))"
    [(longInput,"(11, 12)","(21, 0, 17, 2)")]
  argumentCase "adapt a compacted fork to a single leaf"
    (forwardedPair ++ ["change 0 p = (snd (snd p)+2,fst (fst p)+1)",
                       "change k p = change (k-1) p"])
    "(fst (change 1 ((0,0),(0,n+1))),use 2 (change 1 ((0,0),(0,n+3))))"
    [(longInput,"(11, 13)","(21, 0, 17, 2)")]
  argumentCase "reuse both projections independently"
    (forwardedPair ++ changePair ++ ["right 0 p = snd p","right k p = right (k-1) p"])
    ("(fst (change 1 (n+1,2)),snd (change 1 (5,n+2))," ++
     "use 2 (change 1 (n+3,5)),right 1 (change 2 (1,n+4)))")
    [(longInput,"(11, 11, 13, 13)","(31, 0, 19, 4)")]
  argumentCase "consumer needs two nested result paths"
    ["stats 0 = ((1,1),2)",
     "stats k = let p = stats (k-1) in ((fst (fst p)+1,snd (fst p)+fib k),snd p+2)",
     "use 0 p = fst (fst p) + snd p","use k p = use (k-1) p"]
    "use 2 (stats n)" [(longInput,"27","(33, 1, 25, 10)")]
  argumentCase "consumer shares an escaping pair" pipeline "let p = stats n in (use 2 p,p)"
    [("[1,2,3,4]","(5, 5, 12)","(57, 8, 18, 7)")]
  -- Combining consumers first leaves a single edge for producer fusion.
  let foldCase name program value report =
        paired name program [(longInput,value,report)]
      sizesBinding = "  let ys = map (\\x -> length (forest x)) (forest i)"
      selectedBinding = "  let ys = filter (\\x -> x < 5) (map (\\x -> length (forest x)) (forest i))"
      reduce binding result = ["step (_, (s,i)) =", binding, "  in (s," ++ result ++ ")"]
  paired "sum and product in one traversal" (reduce sizesBinding "(sum ys,product ys)")
    [("0","2","(3, 0, 8, 1)"),("[0,3]","(3, 0)","(12, 0, 11, 2)"),
     (longInput,"(36, 40320)","(63, 0, 17, 2)")]
  foldCase "independent ordered updates with a capture"
    ["step ((_,n),(s,i)) =",sizesBinding,
     "      a = foldl (\\acc x -> acc*2+x) 3 ys",
     "      b = foldl (\\acc x -> if x < 4 then acc+n else acc+x) 5 ys",
     "  in (s,a+b)"] "1437" "(63, 0, 16, 1)"
  foldCase "one fold function with two seeds"
    ["step (_, (s,i)) =",sizesBinding,
     "      run seed xs = foldl (\\a x -> a*2+x) seed xs",
     "  in (s,(run 2 ys,run 5 ys))"] "(1014, 1782)" "(63, 0, 17, 2)"
  foldCase "two folds after a filter" (reduce selectedBinding "(sum ys,product ys)")
    "(10, 24)" "(63, 0, 17, 2)"
  foldCase "two folds after a slice"
    (reduce "  let ys = take 3 (dropWhile (\\x -> x < 3) (map (\\x -> length (forest x)) (forest i)))"
      "(sum ys,product ys)") "(12, 60)" "(33, 0, 17, 2)"
  foldCase "two folds after a zip"
    ["step (_, (s,i)) =", "  let sizes xs = map (\\x -> length (forest x)) xs",
     "      ys = zipWith (\\x y -> x+y) (sizes (forest s)) (sizes (forest i))",
     "  in (s,(sum ys,product ys))"] "(22, 672)" "(45, 0, 17, 2)"
  foldCase "retain a returned list while combining folds"
    (reduce sizesBinding "((sum ys,product ys),ys)")
    "[(36, 40320), 1, 2, 3, 4, 5, 6, 7, 8]" "(89, 16, 26, 11)"
  foldCase "late independent seed"
    ["step (_, (s,i)) =",sizesBinding,"      a = sum ys","      seed = length (forest s)",
     "      b = foldl (\\acc x -> acc*2+x) seed ys","  in (s,(a,b))"]
    "(36, 1526)" "(69, 0, 17, 2)"
  foldCase "second seed reads the first result"
    ["step (_, (s,i)) =",sizesBinding,"      a = sum ys",
     "  in (s,foldl (\\acc x -> acc*2+x) a ys)"] "9718" "(99, 16, 24, 9)"
  foldCase "intervening use prevents pairing"
    ["step (_, (s,i)) =",sizesBinding,"      a = sum ys",
     "      b = foldl (\\acc x -> acc*2+x) (a+1) ys","  in (s,(a,b))"]
    "(36, 9974)" "(99, 16, 25, 10)"
  paired "count as a second fold" (reduce selectedBinding "(sum ys,length ys)")
    [("0","1","(3, 0, 8, 1)"),(longInput,"(10, 4)","(63, 0, 17, 2)")]
  paired "seeded count as the first fold"
    (["score [] = 7","score (_:xs) = 3 + score xs"] ++ reduce selectedBinding "(score ys,product ys)")
    [("0","(7, 1)","(3, 0, 9, 2)"),(longInput,"(19, 24)","(63, 0, 17, 2)")]
  foldCase "preserve another use of the first result"
    ["step (_, (s,i)) =",sizesBinding,"      a = sum ys","      b = product ys",
     "  in (s,((a,b),a))"] "((36, 40320), 36)" "(63, 0, 18, 3)"
  foldCase "interleaved fold pairs on distinct inputs"
    ["step (_, (s,i)) =", "  let sizes xs = map (\\x -> length (forest x)) xs",
     "      a = sizes (forest s)", "      b = sizes (forest i)",
     "      c = sum a", "      d = sum b", "      e = product a", "      f = product b",
     "  in (s,((c,e),(d,f)))"]
    "((12, 40), 36, 40320)" "(89, 0, 19, 4)"
  foldCase "two counters with separate strides"
    (["score [] = 7","score (_:xs) = 3 + score xs"] ++ reduce selectedBinding "(score ys,length ys)")
    "(19, 4)" "(63, 0, 17, 2)"
  foldCase "two folds on an existing list"
    ["step (_, (s,i)) =", "  let xs = forest i",
     "      a = foldl (\\acc x -> acc + length (forest x)) 0 xs",
     "      b = foldl (\\acc x -> acc * length (forest x)) 1 xs",
     "  in (s,(a,b))"]
    "(36, 40320)" "(115, 0, 17, 2)"
  paired "four independent folds with regrouped results"
    ["step (_, (s,i)) =",
     sizesBinding,
     "      a = sum ys",
     "      b = product ys",
     "      c = foldl (\\acc x -> acc*2+x) 3 ys",
     "      d = foldl (\\acc x -> acc+x*2) 7 ys",
     "  in (s,((a,b),(c,d)))"]
    [("0","(2, 3, 7)","(3, 0, 10, 3)"),
     (longInput,"((36, 40320), 1270, 79)","(63, 0, 19, 4)")]
  paired "three filtered folds including a count"
    (reduce selectedBinding "(sum ys,product ys,length ys)")
    [("0","[0, 1]","(3, 0, 10, 3)"),
     (longInput,"(10, 24, 4)","(63, 0, 18, 3)")]
  foldCase "reuse an interior pair of a fused result"
    ["step (_, (s,i)) =",
     sizesBinding,
     "      a = sum ys",
     "      b = product ys",
     "      c = foldl (\\acc x -> acc*2+x) 3 ys",
     "      bc = (b,c)",
     "      abc = (a,bc)",
     "  in (s,(abc,bc))"]
    "((36, 40320, 1270), 40320, 1270)" "(63, 0, 19, 4)"
  foldCase "a seed reads the middle result of a group"
    ["step (_, (s,i)) =",
     sizesBinding,
     "      a = sum ys",
     "      b = product ys",
     "      c = foldl (\\acc x -> acc*2+x) 3 ys",
     "      d = foldl (\\acc x -> acc+x*2) b ys",
     "      e = sum ys",
     "  in (s,(a,b,c,d,e))"]
    "(36, 40320, 1270, 40392, 36)" "(99, 16, 30, 15)"
  foldCase "same first two folds with different third updates"
    ["step (_, (s,i)) =",
     "  let sizes xs = map (\\x -> length (forest x)) xs",
     "      ys = sizes (forest i)",
     "      zs = sizes (forest s)",
     "      a = sum ys",
     "      b = product ys",
     "      c = foldl (\\acc x -> acc*2+x) 3 ys",
     "      d = sum zs",
     "      e = product zs",
     "      f = foldl (\\acc x -> acc+x*2) 7 zs",
     "  in (s,((a,b,c),(d,e,f)))"]
    "((36, 40320, 1270), 12, 40, 31)" "(89, 0, 21, 6)"
  -- The result expression runs only on an exit. Its inputs are the
  -- final accumulator values, including defaults for missed searches.
  paired "combine four answers without a temporary tuple"
    ["step (_, (s,i)) =",sizesBinding,"      a = sum ys","      b = product ys",
     "      c = foldl (\\acc x -> acc*2+x) 3 ys",
     "      d = foldl (\\acc x -> acc+x*2) 7 ys",
     "  in (s,(a+b)*(c+d))"]
    [("0","10","(3, 0, 8, 1)"),(longInput,"54440244","(63, 0, 16, 1)")]
  foldCase "use a filtered count in the exit"
    (reduce selectedBinding "(sum ys + product ys)*length ys")
    "136" "(63, 0, 16, 1)"
  foldCase "combine answers on early producer exhaustion"
    (reduce "  let ys = takeWhile (\\x -> x < 5) (map (\\x -> length (forest x)) (forest i))"
      "sum ys + product ys") "34" "(32, 0, 16, 1)"
  let seeking = ["seek n [] = n+2","seek n (x:xs) = if n < x then x else seek n xs"]
  paired "combine two search results on completion or exhaustion"
    (seeking ++ reduce sizesBinding "seek 1 ys + seek 4 ys")
    [("0","9","(3, 0, 8, 1)"),(longInput,"7","(33, 0, 18, 3)")]
  paired "combine search results with a reduction"
    (seeking ++ ["step (_, (s,i)) =",sizesBinding,"      a = sum ys",
     "      b = seek 1 ys","      c = seek 5 ys","  in (s,(a+b)*c)"])
    [("0","21","(3, 0, 8, 1)"),(longInput,"228","(63, 0, 18, 3)")]
  paired "a branch still needs the original answers"
    ["step ((_,n),(s,i)) =",sizesBinding,"      a = sum ys","      b = product ys",
     "      c = a+b","  in (s,if n < 5 then (c,a) else (c,b))"]
    [("0","(1, 0)","(3, 0, 9, 2)"),(longInput,"(40356, 40320)","(63, 0, 18, 3)")]
  foldCase "outside operand stays in the caller"
    ["step ((_,n),(s,i)) =",sizesBinding,"      a = sum ys","      b = product ys",
     "  in (s,a*n+b)"] "41904" "(63, 0, 17, 2)"
  paired "same two folds with distinct exits across decision arms"
    ["step ((_,n),(s,i)) =",sizesBinding,
     "  in (s,if n < 5 then sum ys + product ys else sum ys * product ys)"]
    [("0","1","(5, 0, 8, 1)"),(longInput,"1451520","(89, 16, 24, 9)")]
  paired "one arm returns a tuple and the other uses arithmetic"
    ["step ((_,n),(s,i)) =",sizesBinding,
     "  in (s,if n < 5 then (sum ys,product ys) else (sum ys + product ys,9))"]
    [("0","2","(5, 0, 8, 1)"),(longInput,"(40356, 9)","(89, 16, 25, 10)")]
  foldCase "combine results across an independent group"
    ["step (_, (s,i)) =",sizesBinding,"      a = sum ys","      b = product ys",
     "      first = a+b","      zs = map (\\x -> length (forest x)) (forest s)",
     "      c = sum zs","      d = product zs","      second = c*d",
     "  in (s,(first,second))"]
    "(40356, 480)" "(89, 0, 17, 2)"
  -- A completed search bypasses its entire update. A zero payload
  -- is a hit, and each search has its own result and default.
  paired "sum and first witness" (reduce sizesBinding "(sum ys,any (\\x -> 2 < x) ys)")
    [("0","1","(3, 0, 8, 1)"),("[0,1,2]","(3, 0)","(15, 0, 12, 2)"),
     (longInput,"(36, 1)","(63, 0, 18, 3)")]
  foldCase "first counterexample before a sum"
    (reduce sizesBinding "(all (\\x -> x < 3) ys,sum ys)") "37" "(63, 0, 17, 2)"
  paired "two independent witnesses around a fold"
    (reduce sizesBinding "(find (\\x -> 2 < x) ys,sum ys,find (\\x -> 5 < x) ys)")
    [("[1,2]","(1, 3, 1)","(12, 0, 12, 3)"),
     (longInput,"((1, 3), 36, 1, 6)","(63, 0, 22, 7)")]
  paired "skip expensive predicate after a hit but keep summing"
    (["fib 0 = 1","fib 1 = 1","fib n = fib (n-1) + fib (n-2)"] ++
     reduce sizesBinding "(sum ys,any (\\x -> 0 < fib x) ys)")
    [("[1,18,19]","(38, 1)","(52, 0, 13, 3)")]
  foldCase "filtered counter between two searches"
    (reduce selectedBinding "(find (\\x -> 2 < x) ys,length ys,all (\\x -> x < 3) ys)")
    "[(1, 3), 4]" "(63, 0, 21, 6)"
  paired "computed default uses an invariant capture"
    ["seek n [] = (n,n+1)","seek n (x:xs) = if 2 < x then (x,n) else seek n xs",
     "step ((_,n),(s,i)) =",sizesBinding,"  in (s,(sum ys,seek n ys))"]
    [("[0,1,2]","(3, 6, 7)","(15, 0, 13, 3)"),
     (longInput,"(36, 3, 44)","(63, 0, 19, 4)")]
  paired "call the search default only on a miss"
    ["fib 0 = 1","fib 1 = 1","fib n = fib (n-1) + fib (n-2)",
     "seek n [] = fib n","seek n (x:xs) = if 0 < x then x else seek n xs",
     "step ((_,n),(s,i)) =",sizesBinding,"  in (s,(sum ys,seek n ys))"]
    [("[0,0]","3","(15, 2, 8, 1)"),("[1,18,19]","(38, 1)","(50, 0, 13, 3)")]
  paired "zero witness stays distinct from a miss"
    (["seek [] = 42","seek (x:xs) = if x < 3 then x else seek xs"] ++
     reduce sizesBinding "(seek ys,sum ys)")
    [("[0,1,2]","4","(15, 0, 12, 2)"),("[5,4]","(42, 9)","(18, 0, 11, 2)")]
  -- The combined loop may stop only when every search has answered.
  foldCase "two searches finish on the same row"
    (reduce sizesBinding "(all (\\x -> x < 3) ys,any (\\x -> 2 < x) ys)")
    "2" "(18, 0, 18, 3)"
  paired "finish when the last witness arrives or the input ends"
    (reduce sizesBinding "(find (\\x -> 1 < x) ys,find (\\x -> 4 < x) ys)")
    [("0","(1, 1)","(3, 0, 9, 2)"),("[1,2]","((1, 2), 1)","(12, 0, 13, 4)"),
     (longInput,"((1, 2), 1, 5)","(33, 0, 21, 6)")]
  foldCase "first search finishes last"
    (reduce sizesBinding "(find (\\x -> 4 < x) ys,find (\\x -> 1 < x) ys)")
    "((1, 5), 1, 2)" "(33, 0, 21, 6)"
  paired "stop before mapping an expensive suffix"
    (["fib 0 = 1","fib 1 = 1","fib n = fib (n-1) + fib (n-2)"] ++
     reduce "  let ys = map (\\x -> fib (length (forest x))) (forest i)"
       "(any (\\x -> 0 < x) ys,find (\\x -> 1 < x) ys)")
    [("[1,2]","(1, 1, 2)","(20, 2, 14, 5)"),
     ("[1,2,30,31]","(1, 1, 2)","(20, 2, 16, 5)")]
  foldCase "four searches finish on different rows"
    (reduce sizesBinding "(headMaybe ys,find (\\x -> 2 < x) ys,all (\\x -> x < 6) ys,any (\\x -> 0 < x) ys)")
    "((1, 1), (1, 3), 2)" "(42, 0, 24, 9)"
  paired "independent captures and defaults of the same search"
    (["seek n [] = (n,n+1)","seek n (x:xs) = if n < x then (x,n) else seek n xs"] ++
     reduce sizesBinding "(seek 2 ys,seek 5 ys)")
    [("[1,2,3,4]","((3, 2), 5, 6)","(25, 0, 16, 5)"),
     (longInput,"((3, 2), 6, 5)","(42, 0, 21, 6)")]
  paired "zero counts as a completed search"
    (["seek [] = 42","seek (x:xs) = if x < 3 then x else seek xs"] ++
     reduce sizesBinding "(seek ys,find (\\x -> 2 < x) ys)")
    [("[0,1,3,9]","(0, 1, 3)","(16, 0, 16, 5)")]
  foldCase "a bounded producer ends before the last hit"
    (reduce "  let ys = takeWhile (\\x -> x < 5) (map (\\x -> length (forest x)) (forest i))"
      "(find (\\x -> 2 < x) ys,find (\\x -> 6 < x) ys)")
    "((1, 3), 1)" "(32, 0, 19, 4)"
  foldCase "searches share a zip of filtered inputs"
    ["step (_, (s,i)) =", "  let sizes xs = map (\\x -> length (forest x)) xs",
     "      a = filter (\\x -> x < 5) (sizes (forest s))",
     "      b = filter (\\x -> 2 < x) (sizes (forest i))",
     "      ys = zipWith (\\x y -> x+y) a b",
     "  in (s,(find (\\x -> 5 < x) ys,any (\\x -> 7 < x) ys))"]
    "((1, 9), 1)" "(54, 0, 20, 5)"
  foldCase "second search depends on the first answer"
    ["seek n [] = 0","seek n (x:xs) = if n < x then x else seek n xs",
     "step (_, (s,i)) =",sizesBinding,"      a = seek 2 ys","  in (s,(a,seek a ys))"]
    "(3, 4)" "(88, 16, 25, 10)"
  foldCase "two folds and three independent searches"
    (reduce sizesBinding "(sum ys,find (\\x -> 2 < x) ys,product ys,any (\\x -> x < 3) ys,all (\\x -> x < 9) ys)")
    "(36, (1, 3), 40320, 1, 1)" "(63, 0, 23, 8)"
  composed "result becomes state" ["step ((s,n),_) = (g n,g s)"] "2" "50"
    [("6","2","(57, 10, 4, 1)"),("0","377","(1509, 24, 4, 1)"),("2","1","(9, 2, 4, 1)")]
  composed "branch selects both fields"
    ["step ((s,n),_) = if n < 2 then (g s,n) else (g n,s)"] "2" "48"
    [("6","2","(51, 10, 4, 1)"),("1","1","(1507, 24, 4, 1)"),
     ("3","377","(11, 4, 4, 1)"),("0","0","(11, 4, 4, 1)")]
  -- The wide literal requires local pricing with a paid outer slot.
  -- Its sibling still has to finish within the small predictor budget.
  composed "local expression fallback"
    ["step ((s,n),_) = (s,if n < 10 then g n + 18446744073709551616 else g n)"]
    "2" "50" [("6","18446744073709551629","(51, 10, 9, 6)"),("18","4181","(16723, 34, 4, 1)")]
  let countBody expr = ["walk (PackFix []) = 0","walk (PackFix (x:xs)) = " ++ expr,
                        "step (_, (s,i)) = (s,walk i)"]
      tree = selectedTree "1 + walk x + walk (PackFix xs)"
      links = countBody "1 + walk (PackFix xs)"
      tailLinks seed = ["go (PackFix []) a = a","go (PackFix (_:xs)) a = go (PackFix xs) (a+1)",
                        "step ((s,_),(_,i)) = (s,go i " ++ seed ++ ")"]
  composed "boundary size" (countBody "1 + walk x + walk (PackFix xs)") "42" "24"
    [("0","0","(1, 0, 4, 1)"),("1000000000000","1000000000000","(1, 0, 4, 1)"),
     ("[1,2,2]","8","(1, 0, 7, 1)")]
  -- The temporary list is used only for the fold. Its two links
  -- disappear, but both occurrences of i contribute to the sum.
  composed "virtual tree"
    (take 2 tree ++ ["step (_, (s,i)) = (s,walk (PackFix [i,i]))"]) "42" "32"
    [("8","18","(1, 0, 4, 1)"),("[7]","18","(1, 0, 5, 1)"),("[1,2,2]","18","(1, 0, 7, 1)")]
  -- Keep the inner tree as state and use it twice in the outer fold.
  -- The result is 6*(stateSize+inputSize)+18, including wide values.
  composed "weighted edited tree"
    (take 2 (countBody "walk x + walk (PackFix xs) + 3") ++
     ["step (_, (s,i)) = let next = PackFix [s,i] in (next,walk (PackFix [next,next]))"])
    "[1,2,2]" "150"
    [("[7]","114","(1, 0, 10, 3)"),
     ("36893488147419103232","221360928884514619518","(1, 0, 22, 9)"),
     ("3","221360928884514619548","(1, 0, 24, 9)")]
  composed "selected boundary"
    (take 2 tree ++ ["step ((_,n),(s,i)) = (s,walk (if n == 0 then s else i))"]) "42" "24"
    [("0","42","(1, 0, 4, 1)"),("1000000000000","1000000000000","(1, 0, 4, 1)")]
  composed "compressed tree stack" tree "42" "24"
    [("0","42","(171, 3, 4, 1)"),("1","1","(7, 1, 4, 1)"),("1000","1000","(4003, 3, 4, 1)")]
  composed "ordinary tree stack" tree "42" "34"
    [("[7]","8","(35, 4, 5, 1)"),("[1,2,2]","8","(35, 7, 7, 1)")]
  composed "opposite child order" (selectedTree "walk (PackFix xs) + walk x + 1") "42" "40"
    [("8","8","(35, 3, 4, 1)"),("(3,(0,(0,(2,4))))","13","(55, 8, 8, 1)")]
  -- Runs of zero frames end, resume and change label along one path.
  composed "zero runs in a tree" tree "42" "80"
    [("(3,(0,(0,(2,4))))","13","(55, 8, 8, 1)"),
     ("((1,0),((0,(5,1)),(2,(0,9))))","25","(103, 10, 10, 1)")]
  -- Ten levels of two-link frames above 511 ordinary input cells.
  let balanced = iterate (\x -> "(" ++ x ++ "," ++ x ++ ")") "0" !! 10
  composed "balanced tree stack" tree "42" "2200"
    [(balanced,"1023","(4095, 19, 515, 1)")]
  composed "converted spine" links "42" "32"
    [("1000","1000","(1003, 0, 4, 1)"),("[1,2,2]","3","(6, 0, 7, 1)")]
  -- Only the length of the mapped list matters. Its unit count also
  -- supplies a second affine fold. One traversal, no intermediate list.
  composed "combined spine folds"
    ["pairs [] = []","pairs (x:xs) = (x,x):pairs xs",
     "size [] = 0","size (_:xs) = 1 + size xs",
     "score [] = 7","score (_:xs) = score xs + 3",
     "step (_, (s,PackFix i)) = let xs = pairs i in (s,(size xs,score xs))"] "42" "80"
    [("0","8","(3, 0, 4, 1)"),("[1,2,2]","(3, 16)","(6, 0, 8, 2)"),
     ("1000","(1000, 3007)","(1003, 0, 5, 2)")]
  composed "tail spine" (tailLinks "0") "42" "32"
    [("1000","1000","(1003, 0, 4, 1)"),("[1,2,2]","3","(6, 0, 7, 1)")]
  composed "tail spine crosses immediate limit" (tailLinks "s") "9223372036854775807" "32"
    [("2","9223372036854775809","(5, 0, 6, 3)")]
  composed "wide tail spine"
    ["go x (PackFix []) = x","go x (PackFix (_:xs)) = go (5+x) (PackFix xs)",
     "step ((s,_),(_,i)) = (s,go s i)"]
    "18446744073709551608" "40"
    [("2","18446744073709551618","(5, 0, 9, 4)"),("[1,2,2]","18446744073709551623","(6, 0, 13, 6)"),
     ("1000","18446744073709556608","(1003, 0, 10, 2000)")]
  let extend = "extendTree a (PackFix xs) = prependLeaves a xs"
      foldHeads expr = [extend,"go (PackFix []) a = a",
                        "go (PackFix (x:xs)) a = " ++ expr,"step (_, (s,i)) = (s,go i s)"]
      sumHeads args = foldHeads ("go (PackFix xs) (extendTree " ++ args ++ ")")
      rightSum = foldHeads "extendTree (go (PackFix xs) a) x"
  composed "carried sum" (sumHeads "a x") "18446744073709551608" "80"
    [("0","18446744073709551608","(3, 0, 6, 1)"),("[8]","18446744073709551616","(4, 0, 9, 3)"),
     ("[1,2,5]","18446744073709551616","(6, 0, 12, 5)"),
     ("(9,1)","18446744073709551617","(5, 0, 11, 5)"),
     ("(9,1000)","18446744073709551617","(1004, 0, 11, 2003)")]
  -- A tree on the left makes addition build ordinary pairs.
  composed "tree seed" (sumHeads "a x") "[1]" "200"
    [("[1]","[0, 1]","(4, 0, 7, 2)")]
  composed "head on the left" (sumHeads "x a") "2" "200"
    [("[[1,2]]","[0, 0, 1, 2]","(4, 0, 9, 3)")]
  -- Equal sums can cross the first limb boundary at different
  -- resumes. The stack compresses only up to its first saved nonzero.
  composed "saved heads"
    [extend,"go (PackFix []) = PackFix []","go (PackFix (x:xs)) = extendTree (go (PackFix xs)) x",
     "step (_, (s,i)) = (s,go i)"] "42" "80"
    [("1000","0","(2003, 1, 4, 1)"),("[0,1]","1","(7, 3, 6, 1)"),("[1,0]","1","(7, 3, 5, 1)"),
     ("[9223372036854775807,1,1]","9223372036854775809","(9, 6, 9, 2)"),
     ("[1,1,9223372036854775807]","9223372036854775809","(9, 6, 10, 3)")]
  composed "zero runs in a list"
    [extend,"go (PackFix []) = PackFix []","go (PackFix (x:xs)) = extendTree (go (PackFix xs)) x",
     "step (_, (s,i)) = (s,go i)"] "42" "100"
    [("[0,0,0,1,0,0,0]","1","(17, 4, 8, 1)"),("(0,(0,(7,50)))","7","(109, 4, 7, 1)")]
  composed "invariant right seed" rightSum "18446744073709551608" "80"
    [("0","18446744073709551608","(3, 0, 6, 1)"),("[1,2,5]","18446744073709551616","(9, 6, 12, 5)"),
     ("[8,0]","18446744073709551616","(7, 3, 10, 4)"),("[0,8]","18446744073709551616","(7, 3, 12, 5)")]
  composed "right fold tree seed" rightSum "[1]" "300"
    [("[1]","[0, 1]","(5, 2, 7, 2)")]
  composed "changing right seed" (foldHeads "extendTree (go (PackFix xs) x) x") "2" "300"
    [("[[1,2]]","[0, 0, 1, 2]","(5, 2, 9, 3)")]
  -- Crossing 2^64 increases the live bound once for each of two
  -- successive sums. Later trips reuse that same serial reserve.
  composed "wide counter"
    ["go x 0 = x","go x n = go (5+x) (n-1)","step ((s,n),_) = (s,go s n)"]
    "18446744073709551608" "32"
    [("0","18446744073709551608","(3, 0, 6, 1)"),("1","18446744073709551613","(4, 0, 7, 2)"),
     ("2","18446744073709551618","(5, 0, 9, 4)"),("1000","18446744073709556608","(1003, 0, 10, 2000)")]
  -- The remainder bounds the next iteration. A large initial seed
  -- can still make both the product and sum allocate on the first.
  let modular expr result = ["go 0 x = x","go k x = go (k-1) (" ++ expr ++ ")",
                             "step ((s,n),_) = " ++ result]
      mix = modular "(x * 48271 + k) % 2147483647" "(s,go n s)"
  composed "bounded arithmetic" mix "42" "32"
    [("0","42","(3, 0, 4, 1)"),("1000","20345285","(1003, 0, 4, 1)")]
  composed "wide intermediate" mix "9223372036854775807" "300"
    [("1","48272","(4, 0, 8, 5)"),("3","1839308811","(6, 0, 8, 5)")]
  -- The final numeral fits, but compressing the output pair adds one.
  composed "wide compressed output"
    (modular "(x % 2) + 9223372036854775806" "(0,go n s)") "1" "200"
    [("1","9223372036854775807","(4, 0, 4, 1)")]
  -- The same value flows to both fields. Its exact value determines
  -- the next record's countdown even though the update stays small.
  composed "modular state"
    (modular "(x * x + k) % 11" "let r = go s n in (r,r)") "2" "600"
    [("1","10","(5, 0, 4, 1)"),("3","6","(13, 0, 4, 1)"),("0","6","(9, 0, 4, 1)")]
  -- A predicate needs the exact result even when both arms only
  -- forward it to output. The next countdown exposes a wrong choice.
  suspended "predicate overrides output shortcut"
    (modular "(x * x + k) % 11" "let r = go s n in if r == 10 then (1,r) else (3,r)")
    "10" [("1","10"),("2","5"),("2","6")]
    (Just ["(5, 0, 4, 1)","(4, 0, 4, 1)","(6, 0, 4, 1)"])
  -- The first arm only needs the representation. A use in the
  -- second arm still forces the shared producer to return its value.
  suspended "state demand from one arm"
    (modular "(x * x + k) % 11" "let r = go s n in if n == 0 then (1,r) else (r,r)")
    "10" [("1","10"),("0","6"),("2","5")]
    (Just ["(5, 0, 4, 1)","(13, 0, 4, 1)","(4, 0, 4, 1)"])
  -- Neither arm affects state or debits. Keep the call's equation,
  -- but computing its exact result would exhaust the predictor.
  check "omit output predicate from time" $ do
    let program = modular "(x * x + k) % 11" "(s,if go n s == 0 then 5 else 6)"
    clock :| helpers <- compile timeBundle (unlines program) >>= decode
    linked clock helpers $ \predict -> do
      result <- predict ["--state","2","--instructions","1"] "0\n1000\n"
      unless (result == (ExitSuccess,"3\n1003\n","")) (fail ("output predicate: " ++ show result))
  -- A repeated child invalidates the schedule. Changing the increment
  -- preserves the schedule but invalidates the result equation.
  suspended "overlapping children" (countBody "1 + walk x + walk x") "4"
    [("[7]","3"),("8","1")] Nothing
  -- The visit equation holds here, but the left result contributes
  -- twice. These two trees have the same size and different weights.
  suspended "reused child sum"
    (countBody "let l = walk x in let r = walk (PackFix xs) in l+l+r+1") "48"
    [("8","8"),("[7]","15")] Nothing
  suspended "nonzero tree leaf"
    ("walk (PackFix []) = 1" : drop 1 (countBody "walk x + walk (PackFix xs) + 1")) "48"
    [("0","1"),("[7]","17")] Nothing
  suspended "different increment" (selectedTree "2 + walk x + walk (PackFix xs)") "4"
    [("8","16"),("[7]","16")] Nothing
  composed "two invariant calls" (accumulating "go (k-1) (g 3 + x + g 4)") "2" "60"
    [("1","2","(38, 6, 4, 1)"),("0","89","(357, 18, 4, 1)")]
  composed "wide accumulator"
    ["go 0 x = x","go k x = go (k-1) (g 6 + x + g 8)","step ((s,n),_) = (go n s,s)"]
    "9223372036854775807" "64"
    [("1","9223372036854775807","(188, 14, 7, 3)"),("2","9223372036854775854","(373, 14, 9, 5)"),
     ("0","9223372036854775948","(3, 0, 6, 1)")]
  -- Every element goes through the outlined kernel. Its frames stay on the
  -- stack until the loop reaches the end of the list.
  composed "summaries inside a map"
    ["work [] = []","work (x:xs) = g x : work xs",
     "step ((s,n),_) = (s,work [0,1,n,n+1,n+2])"] "42" "1000"
    [("0","[1, 1, 1, 1, 2]","(32, 8, 14, 11)"),
     ("12","[1, 1, 233, 377, 610]","(4896, 33, 14, 11)")]
  -- The count of each child changes on every back edge. Only the
  -- outer loop needs the ordinary recurrence.
  composed "changing nested call"
    ["go 0 a = a","go k a = go (k-1) (a + g k)","step ((s,n),_) = (s,go n s)"]
    "42" "1200" [("0","42","(3, 0, 4, 1)"),("18","10986","(43761, 34, 4, 1)")]
  -- A nested output-only shortcut would corrupt the next iteration
  -- and the next record. Calls from the recurrence need real values.
  composed "exact nested state"
    ["go 0 a = a","go k a = go (k-1) ((a * a + k) % 11)",
     "walk 0 x = x","walk n x = walk (n-1) (go x n)","step ((s,n),_) = (walk n s,g s)"]
    "2" "1100"
    [("1","2","(14, 2, 4, 1)"),("2","89","(379, 18, 4, 1)"),("3","5","(41, 6, 4, 1)")]
  -- Failing the additive loop check still permits each child summary.
  composed "duplicate contribution" (accumulating "let a = g 3 in go (k-1) (a + x + a)")
    "2" "120" [("1","2","(20, 4, 4, 1)"),("0","34","(137, 14, 4, 1)")]
  composed "discarded accumulator" (accumulating "go (k-1) (g 4)")
    "2" "100" [("1","2","(28, 6, 4, 1)"),("0","8","(33, 8, 4, 1)")]
  -- A visit equation alone cannot bound arbitrary leaf values.
  suspended "unbounded leaf"
    ["g n decreasing n","g n = if n < 2 then 9223372036854775808 else g (n-2) + g (n-1)",
     "step ((_,n),(s,_)) = (s,g n)"]
    "8" [("2","18446744073709551616"),("6","119903836479112085504")] Nothing
  -- Only the result is live. Repeated empty frames compress into a
  -- numeral, so a thousand pending additions fit in the same five cells.
  suspended "empty continuation"
    ["f 0 = 0", "f n = 1 + f (n-1)", "step ((s,n),_) = (s,f n)"]
    "3" [("1","1"),("1000","1000")]
    (Just ["(5, 1, 4, 1)","(2003, 1, 4, 1)"])
  -- x and y survive the choice in that order. The predicate and the
  -- other operands of the recursive calls must disappear at the jump.
  suspended "branch captures"
    [ "go 0 a b = a - b", "go n a b ="
    , "  let x = a + n", "      y = b + n"
    , "      child = if n < 3 then go (n-1) x b else go (n-1) a y"
    , "  in child + x + 2*y", "step ((s,n),_) = (s,go n s 3)" ]
    "3" [("1","11"),("3","56"),("12","1472")]
    (Just ["(5, 3, 4, 1)","(9, 9, 4, 1)","(27, 36, 4, 1)"])
  -- The callee's frames go on top of the caller's pending frames.
  suspended "nested stacks"
    [ "g n decreasing n", "g n = if n < 1 then 0 else g (n-1) + n * 3"
    , "h n decreasing n", "h n = if n < 1 then 1 else h (n-1) * 2 + g n"
    , "step ((s,n),_) = (s,h n)" ]
    "3" [("1","5"),("2","19"),("5","329")]
    (Just ["(9, 2, 4, 1)","(17, 4, 4, 1)","(53, 10, 4, 1)"])
  suspended "different member arities"
    [ "f n decreasing n", "f 0 = 1", "f n = g (n-1) n + n"
    , "g n a decreasing n", "g 0 a = a", "g n a = f (n-1) + a"
    , "step ((s,n),_) = (s,(f n,g n s))" ]
    "3" [("1","(2, 3)"),("3","(8, 7)"),("12","(85, 74)")] Nothing
  suspended "wide captures under collection"
    [ "f 0 x = x", "f n x = let p = x + n in f (n-1) p + p"
    , "step ((s,n),_) = (s,f n 18446744073709551617)" ]
    "26" [("12","239807672958224171749")] Nothing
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
    "18" (zipWith sample (2:operands) operands) Nothing
  -- Count DIV R8 in these small fixtures. Checking only the outputs
  -- would also pass if both projections still ran separate divisions.
  let countDivides bytes = case BS.breakSubstring (BS.pack [0x49,0xf7,0xf0]) bytes of
        (_,rest) | BS.null rest -> 0 :: Int
                 | otherwise -> 1 + countDivides (BS.drop 3 rest)
      checkDivides expected source = check ("DIV count for " ++ unwords (lines source)) $ do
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
  suspended "shared division" [division] "11" (zipWith (divide pairV) (2:terms) terms) Nothing
  suspended "remainder first" [reversed] "11" (zipWith (divide (flip pairV)) (2:terms) terms) Nothing
  -- The new local at index zero must not alias an older operand.
  checkDivides 2 "step ((s,n),_) = let q = n / 3 in (s,(q,q % 3))"
  checkDivides 2 "step ((s,n),_) = (s,(n / 3,s % 3))"
  checkDivides 2 "step ((s,n),_) = (s,(n / 3,n % 5))"
  checkDivides 2 "step ((s,n),_) = (s,(n / 3,n / 3))"
  let loopParts = [ "go 0 x = x", "go n x = go (n-1) (x % 7 + x / 7)"
                  , "step ((s,n),_) = (s,go n (s+100))" ]
  checkDivides 1 (unlines loopParts)
  suspended "shared division in a transfer" loopParts "3" [("1","18"),("2","6")] Nothing
  -- Only the output and state pairs can allocate. The second output
  -- compresses to a numeral because its quotient is zero.
  suspended "division without intermediate pairs"
    ["step ((s,n),_) = (s,(n / (s+1),n % (s+1)))"]
    "3" [("11","(3, 2)"),("2","3")] (Just ["(1, 0, 5, 2)","(1, 0, 4, 1)"])
  -- Collect while saving a second two-limb product. At three cells
  -- both products cannot survive, and refusal must roll back the state.
  check "overflow under collection" $ do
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
  check "parallel copy" $ do
    let rotate = unlines
          [ "turn 0 x y z = (x,(y,z))", "turn n x y z = turn (n-1) y z x"
          , "step ((s,n),_) = (s,turn n s 3 5)" ]
    rot :| rotBodies <- compile nativeBundle rotate >>= decode
    linked rot rotBodies $ \execute -> do
      result <- execute ["--state","2"] "0\n1\n2\n3\n"
      unless (result == (ExitSuccess,"(2, 3, 5)\n(3, 5, 2)\n(5, 2, 3)\n(2, 3, 5)\n",""))
        (fail ("parallel copy: " ++ show result))
  check "parallel copy with scratch slots" $ do
    let many = unlines
          [ "turn 0 x y z w = (x,(y,(z,w)))", "turn n x y z w = turn (n-1) y z x x"
          , "step ((s,n),_) = (s,turn n s 3 5 7)" ]
    shuffle :| shuffleBodies <- compile nativeBundle many >>= decode
    linked shuffle shuffleBodies $ \execute -> do
      result <- execute ["--state","2"] "0\n1\n2\n"
      unless (result == (ExitSuccess,"(2, 3, 5, 7)\n(3, 5, 2, 2)\n(5, 2, 3, 3)\n",""))
        (fail ("parallel copy with scratch slots: " ++ show result))
  -- A wide literal can collect while earlier operands are staged.
  check "collecting parallel copy" $ do
    let spill = unlines
          [ "f 0 x y = (x,y)", "f n x y = f (n-1) y 18446744073709551617"
          , "step ((s,n),_) = (s,f n s s)" ]
    move :| moveBodies <- compile nativeBundle spill >>= decode
    linked move moveBodies $ \execute -> do
      result <- execute ["--state","2","--cells","24"] "1\n40\n"
      unless (result == (ExitSuccess,"(2, 18446744073709551617)\n(18446744073709551617, 18446744073709551617)\n",""))
        (fail ("collecting parallel copy: " ++ show result))
  check "arithmetic" $ do
    let arithmetic = "step ((s,n),_) = (n,(n*s,(n/(s+1),(n%(s+1),(n-s,n+s)))))"
    arithmeticStep <- compile nativeBundle arithmetic >>= decode
    cost :| costBodies <- compile forecastBundle arithmetic >>= decode
    linked cost costBodies $ \predict -> do
      let inputs = map show ([2^(63::Int),2^(64::Int),2^(128::Int)+1,0] :: [Natural])
      (status,out,err) <- predict ["--state","2"] (unlines inputs)
      unless (status == ExitSuccess && null err) (fail (show (status,out,err)))
      checkDispatch arithmeticStep "2" inputs out
  check "exact thresholds" $ do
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
            stack = spineLen (fstV (sndV report))
            cells = spineLen (fstV (sndV (sndV report)))
            fresh = spineLen (sndV (sndV (sndV report)))
            checkWith k words = execute ["--instructions",show k,"--state",show s,"--cells",show cells,
                                         "--stack",show (max 1 words)] (show n ++ "\n")
            checkAt k = checkWith k stack
        unless (ticks > 0 && cells >= fresh && fresh > 0) (fail ("invalid native report " ++ line))
        ok <- checkAt ticks
        when (stack > 1) $ do
          (status',_,why) <- checkWith ticks (stack-1)
          unless (status' /= ExitSuccess && "StackExhausted" `isInfixOf` why)
            (fail ("loose stack forecast: " ++ show (s,n,report,status',why)))
        unless (ok == (ExitSuccess,show (n+s) ++ "\n","")) (fail (show (s,n,report,ok)))
        (bad,refused,why) <- checkAt (ticks-1)
        unless (bad /= ExitSuccess && null refused && "InstructionLimit" `isInfixOf` why)
          (fail ("inexact forecast: " ++ show (s,n,report,bad,refused,why)))

-- Give the step and the oracle the same stream. Each committed state goes
-- into the next step, so an error in one shows up in the rest.
agree :: Oracle.Program -> Val -> Val -> [Val] -> IO ()
agree program reply initial inputs = do
  let advance s i = do
        r <- either (\why -> Left (showVal i ++ " in state " ++ showVal s ++ ": " ++ why)) Right
               (Oracle.run program (boundary s i))
        pure (fstV r,r)
      answers _ [] = Right []
      answers s (i:is) = advance s i >>= \(s',r) -> (r:) <$> answers s' is
  expected <- either (fail . ("oracle failed on " ++)) pure (answers initial inputs)
  actual <- traceNative reply initial (map showVal inputs)
  forM_ (zip3 inputs expected actual) $ \(i,want,got) ->
    unless (want == got) (fail ("on " ++ showVal i ++ " expected " ++ showVal want ++ ", got " ++ showVal got))
  unless (length actual == length expected) (fail "unexpected native trace length")

accepted :: Val -> Bool
accepted reply = not (isZero reply) && isZero (fstV reply)

-- The compiler must blame the entry with the right diagnostic.
blames :: String -> Int -> Val -> Bool
blames name tag reply = fstV reply == N 2 && case map row (fromListV (sndV reply)) of
  [(80,owner),(k,_)] -> decodeText owner == name && k == tag
  _ -> False

examples :: Runner -> IO (Checks ())
examples run = do
  let dir = "examples/surface"
      inputs = [zeroV,N 2,listV [N 1,N 3,N 5],numbers 2 1,listV [N 2,N 8],N 3,zeroV]
  files <- readSources dir
  pure $ forM_ [n | (n,src) <- files,any ("step " `isPrefixOf`) (lines src)] $ \name -> check name $ do
    reply <- run (nativeBundle name files libraryFiles)
    unless (accepted reply) (fail (diagnostic reply))
    program <- Oracle.load (dir </> name <.> "tel") >>= either fail pure
    agree program reply (N 2) inputs

-- Recorded streams come first. Generated inputs then reach shapes that
-- nobody wrote down.
cases :: Runner -> IO (Checks ())
cases run = do
  (files,fixtures) <- Fixtures.loadFixtures []
  pure $ forM_ fixtures $ \(Fixtures.Fixture name outcome) -> check name $ do
    reply <- run (nativeBundle name files libraryFiles)
    case outcome of
      Left tag -> unless (blames name tag reply) (fail ("expected " ++ show tag ++ ", got " ++ diagnostic reply))
      Right steps -> do
        unless (accepted reply) (fail (diagnostic reply))
        program <- Oracle.load ("test/cases" </> name <.> "tel") >>= either fail pure
        compareStream program reply steps >>= either fail (const (pure ()))
        agree program reply zeroV (Corpus.inputsFor 60 name)

-- Compile each program alone. A program behind a gap is correct, so a
-- better prover may accept it. The entry must then record the change.
corpus :: Runner -> IO (Checks ())
corpus run = do
  entries <- Corpus.loadCorpus
  pure $ forM_ entries $ \entry -> check (Corpus.label entry) $ do
    let src = Corpus.source entry
        wrong reply reason = fail (reason ++ ", got " ++ diagnostic reply ++ "\n" ++ src)
        expect tag reply = unless (blames "Client" tag reply) $
          if accepted reply then fail ("accepted, expected " ++ show tag ++ "\n" ++ src)
          else wrong reply ("expected " ++ show tag)
        matches reply inputs = do
          unless (accepted reply) (wrong reply "expected acceptance")
          program <- either fail pure (Oracle.source "Client" src)
          agree program reply zeroV inputs
    reply <- run (nativeBundle "Client" [("Client",src)] libraryFiles)
    case Corpus.verdict entry of
      Corpus.Accept -> matches reply (Corpus.inputsFor 12 src)
      Corpus.AcceptSmall -> matches reply Corpus.smallInputs
      Corpus.Reject tag -> expect tag reply
      Corpus.Gap tag | accepted reply -> fail ("now accepted, so change this gap to accept\n" ++ src)
                     | otherwise -> expect tag reply

pairedChecks :: Runner -> Checks ()
pairedChecks run = do
  let request mode = mode "Root" [("Root",factorial)] [("Prelude","")]
  check "matches separate builds" $ do
    reply <- run (request buildBundle)
    (step,cost) <- either fail pure (decodeBuild reply)
    let compareOne mode expected = do
          actual <- run (request mode) >>= either fail pure . decodeNative "nl_main"
          unless (actual == expected) (fail "paired and standalone code differ")
    compareOne nativeBundle step
    compareOne forecastBundle cost
    unless (isLeft (decodeBuild (pairV zeroV (sndV (sndV reply)))) &&
            isLeft (decodeBuild (listV (init (fromListV reply))))) (fail "accepted an incomplete build")
  check "verification" (reject run 90 loop)
  check "library without a step" $ do
    library <- run (checkBundle "Root" [("Root","id x = x")] [("Prelude","")])
    unless (library == pairV zeroV zeroV) (fail "library check failed")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let native run = do
        section "emitter" emitterChecks
        section "paired" (pairedChecks run)
        section "native" (nativeChecks run)
        section "forecast" (forecastChecks run)
        section "parallel" (parallelChecks run)
        check "ordered fold" (orderedFoldChecks run)
      suite run options = case options of
        [] -> queryChecks run >> runChecks [] (native run)
        ["--queries"] -> queryChecks run
        "--native":names -> runChecks names (native run)
        "--cases":names -> cases run >>= runChecks names
        "--corpus":names -> corpus run >>= runChecks names
        "--examples":names -> examples run >>= runChecks names
        "--typed":dir:names -> typedChecks run dir names
        _ -> fail ("expected --queries, --native [NAME ...], --cases [NAME ...], --corpus [NAME ...], " ++
                   "--examples [NAME ...] or --typed DIR [--rejects] [NAME ...]")
  -- Without a compiler this interprets the embedded one.
  case args of
    "--compiler":path:rest -> Host.load path Nothing >>= (`suite` rest)
    _ -> suite (Host.fromStep (runImage compilerImage)) args
