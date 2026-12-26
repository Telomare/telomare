-- End-to-end checks for the compiler on source bundles.
module Main (main) where

import Control.Exception (bracket)
import Control.Monad (forM, forM_, unless, when, zipWithM_)
import GraphReply (Definition(..), decodeGraph)
import Backend.X86 (findCCompiler, linkObject)
import Backend.X86.ELF (ElfInput, buildElfModule, elfRelocs, elfBitmap, elfSlots, elfText)
import Backend.X86.ELF (relSymbol)
import qualified Data.ByteString as BS
import Data.List.NonEmpty (NonEmpty(..))
import qualified Data.List.NonEmpty as NE
import qualified Fixtures
import Data.Either (isLeft)
import Data.List (intercalate, isInfixOf, isPrefixOf, mapAccumL)
import Numeric.Natural (Natural)
import System.Directory (getTemporaryDirectory, removeFile)
import System.Environment (getArgs)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), (<.>))
import System.Info (arch, os)
import System.IO (hClose, hSetBuffering, BufferMode(..), openTempFile, stdout)
import System.Process (callProcess, readProcessWithExitCode)
import Runtime.Primitive (Prim(PDivmod), allPrims, primVal)
import Runtime.Value
import qualified CompilerHost as Host
import NativeReply (decodeNative, decodeBuild)
import SourceBundle
import StepChecks
import TypedParity (typedParity, compareStream, traceNative)
import Surface.Compile (cIR, compileFile)
import Surface.Interp (interp)
import Runtime.Image (runImage, prepareInput, snapshot, resolve, executable)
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

-- Compare both evaluators on all four boundary slots, including changes
-- to the state size after a shared recursive call and an input branch.
preparedChecks :: IO ()
preparedChecks = do
  program <- loadClient "self-host/Work.tel"
    [ "step ((a,b),(s,i)) ="
    , "  let x = if b == 0 then 0 else count (forest i)"
    , "  in (i, (x + b, if a == 0 then x else a + count (forest s)))"
    , "count [] = 0"
    , "count (_:xs) = 1 + count xs" ]
  let bytes = snapshot (resolve (executable (cIR program)))
      direct = runImage bytes
      samples = [zeroV,N 3,pairV (N 4) (N 1)]
  forM_ samples $ \input -> do
    let prepared = prepareInput bytes input
    forM_ samples $ \state ->
      unless (prepared state == direct (boundary state input)) (fail "prepared boundary mismatch")

-- Exercise the query protocol with the embedded compiler or a rebuilt
-- executable. Use an empty Prelude so every declaration is explicit.
queryChecks :: Runner -> IO ()
queryChecks run = do
  preparedChecks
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
  portable <- rows 9 program
  schema <- rows 12 program
  terminal <- rows 14 program
  unless (map fst schema == [115,116] && any ((==109) . fst) portable &&
          terminal == schema ++ [(121,zeroV)] ++ portable) (fail "inconsistent portable output")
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
  lib <- rows 15 library
  native <- rows 15 program
  unless (map fst lib == [115,116] && take 4 (map fst native) == [115,116,121,10])
    (fail "inconsistent C bindings")
  expect 10 "test = True" 82
  expect 12 "wire Output = Nat" 83
  forM_ [3,9,10,11,12,13,14,15,16,17] $ \k -> expect k (library ++ loop) 90
  graphChecks run
  putStrLn "Portable, test, interface, warning and schema requests passed"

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
  -- The output formatter borrows the size table for i, which survives
  -- as a child of the next state. Rotate it out and reuse its address.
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
      sharedReport make prefix = do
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
  sharedReport forecastBundle "(1, 0, "
  sharedReport spanBundle "(1, 1, 0, 0, 2, 0, "
  -- Measure the actual step independently of both predictors.
  actual <- run (nativeBundle "Root" [("Root",diamonds)] libraryFiles) >>= either fail pure . decode
  let bounds = map shared [0..90]
  checkDispatch actual "[1]" (replicate 91 "0")
    (unlines ["(1, 0, " ++ show n ++ ", 2)" | n <- bounds])
  -- Replace the outer wrapper on each record. Only the duplicated
  -- child survives. The host must also fit the wide logical sizes
  -- of intermediate subtrees while preparing the next boundary.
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
  orderedFoldChecks run
  parallelChecks run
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
    , "  in (0,emitPlan (NativePlan [] (Straight (LetSlot input (Fan nil answers)))))" ]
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
    , "  in (0,emitPlan (NativePlan [] (Straight root)))" ]
  linked trees treeBodies $ \execute -> do
    let values = [zeroV,N 1,N 3,listV [N 7,N 8,N 9],pairV zeroV (numbers 1 8)]
        inputs = [pairV x y | x <- values, y <- values]
        answer v = listV [primVal p v | p <- take 5 allPrims]
    result <- execute [] (unlines (map showVal inputs))
    unless (result == (ExitSuccess,unlines (map (showVal . answer) inputs),""))
      (fail ("native tree arithmetic: " ++ show result))
  -- Comparisons stop at the end of the shorter spine. Cover ties and
  -- near ties between numerals, ordinary prefixes and wide suffixes
  -- through both helpers.
  orders :| orderBodies <- emit "native spine order"
    [ "  let split i = Seq (Fan First Second) (Use i)"
    , "      root = Seq (sn Second) (Fan nil (fields [split 3,split 4,Use 3,Use 4]))"
    , "  in (0,emitPlan (NativePlan [] (Straight root)))" ]
  linked orders orderBodies $ \execute -> do
    let limit = 2^(63::Int)
        ordinary n = pairV (N 5) (N n)
        values = [zeroV,N 1,N 2,N 3,listV [N 7,N 8],listV [zeroV,N 8],listV [N 7,N 8,N 9],
                  N (limit-1),N limit,N (limit+1),N (2*limit),N (limit*limit),
                  ordinary (limit-2),ordinary (limit-1),ordinary limit,ordinary (2*limit-1)]
        inputs = [pairV x y | x <- values, y <- values]
        answer v = let rs = [primVal p v | p <- take 2 (drop 3 allPrims)] in listV (rs ++ rs)
    result <- execute [] (unlines (map showVal inputs))
    unless (result == (ExitSuccess,unlines (map (showVal . answer) inputs),""))
      (fail ("native spine order: " ++ show result))
  -- Raw division is total even though source divisors must be positive.
  -- A remainder can retain the actual subtree, including its left fields.
  parts :| partBodies <- emit "native division"
    [ "  let part side = DivPart side First Second"
    , "      both = Seq (Fan First Second) (Use 5)"
    , "      results = fields [part False,part True,both]"
    , "  in (0,emitPlan (NativePlan [] (Straight (Seq (sn Second) (Fan nil results)))))" ]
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
    [ "  let double _ acc = Seq (Fan Pass Pass) acc"
    , "      grow = Seq (Skip 2) (foldr double Pass (indices 70))"
    , "      root = Fan nil (Seq grow (Fan (Account CountNodes) (Account CountNodes)))"
    , "  in (0,emitPlan (NativePlan [] (Straight root)))" ]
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
    , "  in (0,emitPlan (NativePlan [] (Straight code)))" ]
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
    , "step _ = (0,emitPlan (NativePlan [] (Straight (Skip 2147483648))))" ]
  refused <- runBoth tooFar "unencodable projection charge" zeroV
  unless (refused == pairV (N 4) zeroV) (fail "accepted a negative projection charge")
  -- Only a saved environment needs to rebuild the list of locals.
  -- Test reads spanning the frame and the underlying input, including
  -- a temporary between bindings, plus reconstruction in both branches.
  saved :| more <- emit "escaping native locals"
    [ "  let inside = fields [ReadSlot 0,ReadSlot 1,ReadSlot 3,First,Second,Pass]"
    , "      branch = LetSlot (literal 18446744073709551617) inside"
    , "      code = LetSlot (ReadSlot 0) (Fan nil (Test Second branch First))"
    , "  in (0,emitPlan (NativePlan [] (Straight (Seq (Skip 2) code))))" ]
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
      -- Every sum takes a cell, so workers can fill the arena.
      wideFib = unlines ["fib n decreasing n",
        "fib n = if n < 2 then n + 18446744073709551616 else fib (n-1) + fib (n-2)",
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
  -- These budgets fit the local suffix or lane with its siblings
  -- pending. The previous geometric loans forced a full retry even
  -- when no worker stole an offer. Withdrawals can throttle the next batch.
  let credits label rows budget debit expected = do
        let source = unlines (["f 0 x = x","f n x = f (n-1) (x+1)"] ++ rows ++
              ["step ((s,n),_) = (s+1,work n [1,2,3,4,5,6,7,8])"])
        code :| defs <- compile nativeBundle source
        linked code defs $ \execute -> do
          let attempt jobs n = execute ["--jobs",jobs,"--instructions",show (n :: Int),"--parallel-stats"] "100000\n"
          forM_ ["4","16"] $ \jobs -> do
            (status,out,err) <- attempt jobs budget
            unless (status == ExitSuccess && out == expected ++ "\n" &&
                    "offers=0" `notElem` words err && all (\x -> x `elem` words err)
                      ["retries=0","attempt_debits=0","debits=" ++ show debit])
              (fail (label ++ " credit split: " ++ show (status,out,err)))
          (ok,answer,_) <- attempt "4" debit
          (bad,refused,why) <- attempt "4" (debit-1)
          unless (ok == ExitSuccess && answer == expected ++ "\n" && bad /= ExitSuccess && null refused &&
                  "InstructionLimit" `isInfixOf` why) (fail (label ++ " instruction threshold"))
  credits "recursive suffix" ["work k [] = 0","work k (x:xs) = f k x + work k xs"]
    1600000 800035 "800036"
  credits "map lanes" ["work k [] = []","work k (x:xs) = f k x : work k xs"]
    800038 800038 "[100001, 100002, 100003, 100004, 100005, 100006, 100007, 100008]"
  profile (unlines (sharingProgram "+1" "n")) "1\n5\n11\n"
    (unlines (replicate 3 "(2, 2, 0, 0, 3, 0, 6, 3)"))
  profile (mapping "k") "0\n3\n4\n8\n9\n" (unlines
    ["(6, 6, 0, 0, 2, 0, 5, 2)", "(30, 30, 0, 0, 23, 6, 26, 23)",
     "(38, 26, 3, 3, 538, 8, 33, 30)", "(89, 50, 6, 3, 566, 16, 61, 58)",
     "(105, 66, 6, 3, 573, 18, 68, 65)"])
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
  profile dependent "8\n" "(15, 15, 0, 0, 3, 0, 6, 3)\n"
  profile independent "0\n8\n" "(6, 4, 1, 1, 260, 0, 9, 6)\n(22, 12, 1, 1, 260, 0, 9, 6)\n"
  -- The resumed sum becomes the next record's countdown. Taking the
  -- left child instead reaches zero in one visit on a numeric input.
  let savedCount child = unlines
        [ "go (PackFix []) = 7", "go (PackFix (x:xs)) = go " ++ child ++ " + 5"
        , "spin 0 x = x", "spin n x = spin (n-1) (x+1)"
        , "step ((s,_),(_,i)) = (go i,spin s 0)" ]
      spines = "1000000000000\n[7]\n0\n"
  profileWithin "350" (savedCount "(PackFix xs)") spines
    (unlines ["(2000000000012, 2000000000003, 1, 1, 257, 1, 6, 3)",
              "(5000000000014, 5000000000010, 1, 1, 257, 1, 7, 3)",
              "(17, 15, 1, 1, 256, 0, 5, 2)"])
  profile (savedCount "x") spines
    (unlines ["(14, 10, 1, 1, 257, 1, 6, 3)", "(21, 15, 1, 1, 257, 1, 7, 3)", "(22, 20, 1, 1, 256, 0, 5, 2)"])
  -- Either parameter can count down. The first sum fits below
  -- 2^128 and the second crosses it. A wide countdown also allocates
  -- for every decrement whose result is at least 2^63.
  let stride result = unlines
        [ "go x 0 = x", "go x n = go (5+x) (n-1)", "step ((s,n),_) = " ++ result ]
  profileAt "340282366920938463463374607431768211448" "160" (stride "(s,go s n)") "0\n1\n2\n20\n"
    (unlines ["(3, 3, 0, 0, 2, 0, 9, 2)", "(4, 4, 0, 0, 5, 0, 12, 5)",
              "(5, 5, 0, 0, 8, 0, 15, 8)", "(23, 23, 0, 0, 62, 0, 69, 62)"])
  profileWithin "160" (stride "(s,go s n)") "9223372036854775810\n"
    "(9223372036854775813, 9223372036854775813, 0, 0, 12912720851596686144, 0, 12912720851596686149, 12912720851596686144)\n"
  profileAt "1000000000000" "160" (stride "let r = go n s in (r,r)") "5\n0\n"
    "(1000000000003, 1000000000003, 0, 0, 3, 0, 6, 3)\n(5000000000008, 5000000000008, 0, 0, 3, 0, 6, 3)\n"
  -- Adding to the counter instead of the accumulator leaves state 2.
  profile (unlines ["go 0 x = x","go n x = go (n-1) (n+1)",
                    "step ((s,n),_) = let r = go s n in (r,r)"]) "2\n0\n"
    "(10, 10, 0, 0, 3, 0, 6, 3)\n(5, 5, 0, 0, 2, 0, 5, 2)\n"
  profile fib "0\n1\n8\n"
    "(3, 3, 0, 0, 2, 0, 5, 2)\n(3, 3, 0, 0, 3, 0, 6, 3)\n(135, 17, 33, 7, 511, 14, 6, 3)\n"
  -- Reversing the two calls changes which root frame compresses.
  -- The first result becomes the next record's state and hence its rank.
  profileWithin "500" (binary "n" "f (n-2) + f (n-1)" "(f n,f s)") "2\n3\n5\n0\n"
    (unlines ["(89, 15, 22, 7, 511, 12, 6, 3)", "(13, 7, 3, 3, 511, 4, 6, 3)",
              "(37, 11, 9, 5, 511, 8, 6, 3)", "(33, 11, 8, 5, 509, 8, 4, 1)"])
  -- Both children skip two ranks. At rank two three links compress.
  profileWithin "500" (binary "0" "f (n-2) + f (n-2)" "(s,f n)") "2\n3\n8\n"
    (unlines ["(7, 5, 1, 1, 256, 2, 5, 2)", "(7, 5, 1, 1, 256, 2, 5, 2)",
              "(63, 11, 15, 4, 510, 8, 5, 2)"])
  -- Rank 64 produces a one-limb sum. Rank 65 pays twice for that
  -- subtree and once for a two-limb sum.
  profileWithin "500" (binary "n" "f (n-1) + f (n-1)" "(s,f n)") "64\n65\n"
    (unlines
      [ "(36893488147419103231, 129, 9223372036854775807, 63, 511, 126, 6, 3)"
      , "(73786976294838206463, 131, 18446744073709551615, 64, 514, 128, 9, 6)" ])
  -- Identical visit counts, different saved results. Use the full trace.
  profile (binary "n" "f (n-2) * f (n-1)" "(s,f n)") "8\n"
    "(135, 17, 33, 7, 510, 14, 5, 2)\n"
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
            cells = 3 + 2*trips + limbs
        in "(" ++ intercalate ", " (map show
             [3+29*trips,3+9*trips,7*trips,4,cells+508,6,cells+3,cells]) ++ ")\n"
  forM_ [(chain,[2,5]),("x + (f 3 + f 4)",[5])] $ \(update,offsets) ->
    profileWithin "1500" (loopWith update stable) (show trips ++ "\n") (expectedLoop offsets)
  -- The second iteration crosses the immediate boundary between its
  -- two additions. A constant charge per trip misses that split.
  profileAt "9223372036854775800" "1000" (loopWith chain stable) "2\n3\n"
    "(61, 21, 14, 4, 516, 6, 11, 8)\n(90, 30, 21, 4, 520, 6, 15, 12)\n"
  profileAt "18446744073709551608" "1000" (loopWith "x + f 0 + f 0" stable) "10\n"
    "(53, 33, 10, 1, 531, 0, 28, 23)\n"
  -- A surrounding fork uses the loop result as the next record's
  -- state. Duplicating x invalidates the additive shortcut.
  let stream = "(go n s,f (s % 7))"
  profileWithin "1000" (loopWith chain stream) "2\n0\n"
    "(63, 21, 15, 5, 515, 6, 10, 7)\n(13, 7, 3, 3, 512, 4, 7, 4)\n"
  profile (loopWith "x + x + f 4" stream) "2\n0\n"
    "(43, 21, 9, 4, 513, 6, 8, 5)\n(9, 5, 2, 2, 385, 2, 7, 4)\n"
  -- Same node count and height can hide different compression. Check
  -- both visit orders, including the single-node case and a numeric
  -- subtree entered with an ordinary continuation already pending.
  let countTree expr = unlines
        [ "walk (PackFix []) = 0", "walk (PackFix (x:xs)) = " ++ expr
        , "step ((_,n),(s,i)) = (s,walk (if n == 0 then s else i))" ]
      trees = "0\n1\n3\n(0,(1,0))\n(1,1)\n[7]\n"
  profileWithin "200" (countTree "1 + walk x + walk (PackFix xs)") trees
    (unlines ["(31, 17, 7, 7, 510, 3, 5, 2)", "(7, 5, 1, 1, 256, 1, 5, 2)",
              "(15, 9, 3, 3, 510, 3, 5, 2)", "(15, 9, 3, 3, 510, 3, 7, 2)",
              "(15, 7, 3, 2, 510, 3, 6, 2)", "(35, 19, 8, 8, 510, 4, 6, 2)"])
  profileWithin "200" (countTree "walk (PackFix xs) + walk x + 1") trees
    (unlines ["(31, 17, 7, 7, 510, 3, 5, 2)", "(7, 5, 1, 1, 256, 1, 5, 2)",
              "(15, 9, 3, 3, 510, 3, 5, 2)", "(15, 9, 3, 3, 510, 3, 7, 2)",
              "(15, 7, 3, 2, 510, 3, 6, 2)", "(35, 19, 8, 8, 510, 4, 6, 2)"])
  noFork :| noDefs <- compile nativeBundle dependent
  when ("nl_x86_fork" `elem` concatMap (map relSymbol . elfRelocs) (noFork:noDefs))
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
    (status,out,err) <- execute ["--state","7","--jobs","4","--cells","1024","--parallel-stats"] "20\n"
    unless (status == ExitSuccess && out == first &&
            "retries=0 debits=43783 " `isInfixOf` err && "serial_finishes=1" `elem` words err)
      (fail ("parallel allocation fallback: " ++ show (status,out,err)))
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
-- The measured stack is the least --stack that completes the step.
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
    unless (status == ExitSuccess && null err && lines out == replicate 2 "(45, 15, 53, 52)")
      (fail ("ordered fold forecast " ++ show result))
    checkDispatch (step :| bodies) "0" (lines inputs) out
  linked step bodies $ \execute -> forM_ ["1","4"] $ \jobs -> do
    result <- execute ["--jobs",jobs,"--instructions","45"] inputs
    unless (result == (ExitSuccess,outputs,"")) (fail ("ordered fold " ++ show result))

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
              , "step ((_,n),(s,i)) = (s," ++ expr ++ ")" ]
        code :| defs <- compile timeBundle source >>= decode
        let calls = map relSymbol (concatMap elfRelocs (code:defs))
        unless (null defs && ("nl_x86_nodes" `elem` calls) == recount)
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
  let weighted = unlines
        [ "walk (PackFix []) = 0"
        , "walk (PackFix (x:xs)) = walk (PackFix xs) + walk x + 3"
        , "step (_, (s,i)) = (PackFix [s,s],(walk s,walk i))" ]
  weightedRoot :| weightDefs <- compile nativeBundle weighted >>= decode
  unless (null weightDefs && all (\r -> relSymbol r `notElem` ["nl_x86_nodes","nl_x86_offer","nl_x86_fork"])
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
    let expected = ["(3, 0, 4, 1)","(3, 0, 5, 2)","(7, 2, 5, 2)","(51, 10, 5, 2)",
                    "(931, 22, 5, 2)","(16723, 34, 5, 2)"]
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
    let expected = ["(127, 10, 4, 1)","(127, 10, 2, 1)",
                    "(36893488147419103231, 126, 69, 9223372036854775809)"]
    unless (result == (ExitSuccess,unlines expected,"")) (fail (show result))
  -- At state zero, the size header and the payload both compress.
  -- Cross the immediate threshold and two limb boundaries. The reserve
  -- includes operands hidden by compression and stays logarithmic.
  wide :| wideBodies <- compile forecastBundle "step (_,(_,i)) = (0,i)" >>= decode
  linked wide wideBodies $ \predict -> do
    let values = [0,1,2^(63::Int),2^(64::Int),2^(128::Int)+1] :: [Natural]
        -- The final zero of (1,1,0) prints as a list terminator.
        expected = ["[1, 0, 1]","[1, 0, 1]","(1, 0, 8, 3)","(1, 0, 15, 6)","(1, 0, 22, 9)"]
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
    unless (status == ExitSuccess && null err && lines out == ["(3, 0, 6, 3)","(7, 0, 6, 3)","(123, 0, 6, 3)"])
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
  -- Same size, different literal. Same code, three inputs. Neither
  -- should introduce a helper. The shared version charges one call.
  forM_ [("+1","n",1),("+2","n",0),("+1","s",0)] $ \(term,arm,countBodies) -> do
    _ :| bodies <- compile nativeBundle (unlines (sharingProgram term arm)) >>= decode
    unless (length bodies == countBodies) (fail ("unexpected sharing for " ++ show (term,arm)))
  suspended "shared decision" (sharingProgram "+1" "n") "3"
    [("1","1"),("5","29"),("11","135")] (Just (replicate 3 "(2, 0, 6, 3)"))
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
    (Just ["(35, 3, 7, 4)","(35, 4, 11, 4)","(35, 7, 17, 4)"])
  suspended "left coefficient" (reverseOrder "pair i (PackFix [])") "16"
    [("[7]","31")] (Just ["(35, 4, 7, 3)"])
  suspended "right coefficient" (reverseOrder "pair (PackFix []) i") "16"
    [("[7]","16")] (Just ["(35, 4, 7, 3)"])
  suspended "nonlinear fold" (edited "walk x * walk (PackFix xs) + 1" "pair i i") "24"
    [("8","2"),("[7]","2"),("[1,2,2]","10")] Nothing
  -- Check serial limits with collection and the cumulative reserve
  -- against the no-GC host. Feeding a computed state to another call
  -- makes an incorrect result visible in the next instruction count.
  -- Run under exactly the forecast's limits for cells and stack.
  let composed name program initial budget samples = do
        let source = unlines (additive ++ program)
            (inputs,values,reports) = unzip3 samples
            args = ["--state",initial]
        rows <- mapM (either fail pure . parseVal) reports
        let limit i = show (maximum (1:map (\v -> spineLen (fstV (iterate sndV v !! i))) rows))
        step@(code :| defs) <- compile nativeBundle source >>= decode
        clock :| helpers <- compile forecastBundle source >>= decode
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
  composed "result becomes state" ["step ((s,n),_) = (g n,g s)"] "2" "50"
    [("6","2","(57, 10, 6, 3)"),("0","377","(1509, 24, 5, 2)"),("2","1","(9, 2, 6, 3)")]
  composed "branch selects both fields"
    ["step ((s,n),_) = if n < 2 then (g s,n) else (g n,s)"] "2" "48"
    [("6","2","(51, 10, 5, 2)"),("1","1","(1507, 24, 5, 2)"),
     ("3","377","(11, 4, 5, 2)"),("0","0","(11, 4, 5, 2)")]
  -- The wide literal requires local pricing with a paid outer slot.
  -- Its sibling still has to finish within the small predictor budget.
  composed "local expression fallback"
    ["step ((s,n),_) = (s,if n < 10 then g n + 18446744073709551616 else g n)"]
    "2" "50" [("6","18446744073709551629","(51, 10, 10, 7)"),("18","4181","(16723, 34, 5, 2)")]
  let countBody expr = ["walk (PackFix []) = 0","walk (PackFix (x:xs)) = " ++ expr,
                        "step (_, (s,i)) = (s,walk i)"]
      -- Selecting either boundary tree at runtime retains the real
      -- traversal and exercises stack pricing in both visit orders.
      selected expr = take 2 (countBody expr) ++
        ["step ((_,n),(s,i)) = (s,walk (if n == 0 then s else i))"]
      tree = selected "1 + walk x + walk (PackFix xs)"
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
  composed "compressed tree stack" tree "42" "24"
    [("0","42","(171, 3, 5, 2)"),("1","1","(7, 1, 5, 2)"),("1000","1000","(4003, 3, 5, 2)")]
  composed "ordinary tree stack" tree "42" "34"
    [("[7]","8","(35, 4, 6, 2)"),("[1,2,2]","8","(35, 7, 8, 2)")]
  composed "opposite child order" (selected "walk (PackFix xs) + walk x + 1") "42" "40"
    [("8","8","(35, 3, 5, 2)"),("(3,(0,(0,(2,4))))","13","(55, 8, 9, 2)")]
  -- Runs of zero frames end, resume and change label along one path.
  composed "zero runs in a tree" tree "42" "80"
    [("(3,(0,(0,(2,4))))","13","(55, 8, 9, 2)"),
     ("((1,0),((0,(5,1)),(2,(0,9))))","25","(103, 10, 11, 2)")]
  -- Ten levels of two-link frames above 511 ordinary input cells.
  let balanced = iterate (\x -> "(" ++ x ++ "," ++ x ++ ")") "0" !! 10
  composed "balanced tree stack" tree "42" "2200"
    [(balanced,"1023","(4095, 19, 516, 2)")]
  composed "empty frames" links "42" "32"
    [("1000","1000","(2003, 1, 5, 2)"),("[1,2,2]","3","(9, 1, 8, 2)")]
  composed "tail spine" (tailLinks "0") "42" "32"
    [("1000","1000","(1003, 0, 5, 2)"),("[1,2,2]","3","(6, 0, 8, 2)")]
  composed "tail spine crosses immediate limit" (tailLinks "s") "9223372036854775807" "32"
    [("2","9223372036854775809","(5, 0, 8, 5)")]
  composed "wide tail spine"
    ["go x (PackFix []) = x","go x (PackFix (_:xs)) = go (5+x) (PackFix xs)",
     "step ((s,_),(_,i)) = (s,go s i)"]
    "18446744073709551608" "40"
    [("2","18446744073709551618","(5, 0, 11, 6)"),("[1,2,2]","18446744073709551623","(6, 0, 15, 8)"),
     ("1000","18446744073709556608","(1003, 0, 12, 2002)")]
  let extend = "extendTree a (PackFix xs) = prependLeaves a xs"
      foldHeads expr = [extend,"go (PackFix []) a = a",
                        "go (PackFix (x:xs)) a = " ++ expr,"step (_, (s,i)) = (s,go i s)"]
      sumHeads args = foldHeads ("go (PackFix xs) (extendTree " ++ args ++ ")")
      rightSum = foldHeads "extendTree (go (PackFix xs) a) x"
  composed "carried sum" (sumHeads "a x") "18446744073709551608" "80"
    [("0","18446744073709551608","(3, 0, 8, 3)"),("[8]","18446744073709551616","(4, 0, 11, 5)"),
     ("[1,2,5]","18446744073709551616","(6, 0, 14, 7)"),
     ("(9,1)","18446744073709551617","(5, 0, 13, 7)"),
     ("(9,1000)","18446744073709551617","(1004, 0, 13, 2005)")]
  -- A tree on the left makes addition build ordinary pairs.
  composed "tree seed" (sumHeads "a x") "[1]" "200"
    [("[1]","[0, 1]","(4, 0, 9, 4)")]
  composed "head on the left" (sumHeads "x a") "2" "200"
    [("[[1,2]]","[0, 0, 1, 2]","(4, 0, 11, 5)")]
  -- Equal sums can cross the first limb boundary at different
  -- resumes. The stack compresses only up to its first saved nonzero.
  composed "saved heads"
    [extend,"go (PackFix []) = PackFix []","go (PackFix (x:xs)) = extendTree (go (PackFix xs)) x",
     "step (_, (s,i)) = (s,go i)"] "42" "80"
    [("1000","0","(2003, 1, 5, 2)"),("[0,1]","1","(7, 3, 7, 2)"),("[1,0]","1","(7, 3, 6, 2)"),
     ("[9223372036854775807,1,1]","9223372036854775809","(9, 6, 10, 3)"),
     ("[1,1,9223372036854775807]","9223372036854775809","(9, 6, 11, 4)")]
  composed "zero runs in a list"
    [extend,"go (PackFix []) = PackFix []","go (PackFix (x:xs)) = extendTree (go (PackFix xs)) x",
     "step (_, (s,i)) = (s,go i)"] "42" "100"
    [("[0,0,0,1,0,0,0]","1","(17, 4, 9, 2)"),("(0,(0,(7,50)))","7","(109, 4, 8, 2)")]
  composed "invariant right seed" rightSum "18446744073709551608" "80"
    [("0","18446744073709551608","(3, 0, 8, 3)"),("[1,2,5]","18446744073709551616","(9, 6, 14, 7)"),
     ("[8,0]","18446744073709551616","(7, 3, 12, 6)"),("[0,8]","18446744073709551616","(7, 3, 14, 7)")]
  composed "right fold tree seed" rightSum "[1]" "300"
    [("[1]","[0, 1]","(5, 2, 9, 4)")]
  composed "changing right seed" (foldHeads "extendTree (go (PackFix xs) x) x") "2" "300"
    [("[[1,2]]","[0, 0, 1, 2]","(5, 2, 11, 5)")]
  -- Crossing 2^64 increases the live bound once for each of two
  -- successive sums. Later trips reuse that same serial reserve.
  composed "wide counter"
    ["go x 0 = x","go x n = go (5+x) (n-1)","step ((s,n),_) = (s,go s n)"]
    "18446744073709551608" "32"
    [("0","18446744073709551608","(3, 0, 7, 2)"),("1","18446744073709551613","(4, 0, 9, 4)"),
     ("2","18446744073709551618","(5, 0, 11, 6)"),("1000","18446744073709556608","(1003, 0, 12, 2002)")]
  -- The remainder bounds the next iteration. A large initial seed
  -- can still make both the product and sum allocate on the first.
  let modular expr result = ["go 0 x = x","go k x = go (k-1) (" ++ expr ++ ")",
                             "step ((s,n),_) = " ++ result]
      mix = modular "(x * 48271 + k) % 2147483647" "(s,go n s)"
  composed "bounded arithmetic" mix "42" "32"
    [("0","42","(3, 0, 6, 3)"),("1000","20345285","(1003, 0, 6, 3)")]
  composed "wide intermediate" mix "9223372036854775807" "300"
    [("1","48272","(4, 0, 10, 7)"),("3","1839308811","(6, 0, 10, 7)")]
  -- The final numeral fits, but compressing the output pair adds one.
  composed "wide compressed output"
    (modular "(x % 2) + 9223372036854775806" "(0,go n s)") "1" "200"
    [("1","9223372036854775807","(4, 0, 6, 3)")]
  -- The same value flows to both fields. Its exact value determines
  -- the next record's countdown even though the update stays small.
  composed "modular state"
    (modular "(x * x + k) % 11" "let r = go s n in (r,r)") "2" "600"
    [("1","10","(5, 0, 6, 3)"),("3","6","(13, 0, 6, 3)"),("0","6","(9, 0, 5, 2)")]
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
  suspended "different increment" (selected "2 + walk x + walk (PackFix xs)") "4"
    [("8","16"),("[7]","16")] Nothing
  composed "two invariant calls" (accumulating "go (k-1) (g 3 + x + g 4)") "2" "60"
    [("1","2","(38, 6, 9, 6)"),("0","89","(357, 18, 7, 4)")]
  composed "wide accumulator"
    ["go 0 x = x","go k x = go (k-1) (g 6 + x + g 8)","step ((s,n),_) = (go n s,s)"]
    "9223372036854775807" "64"
    [("1","9223372036854775807","(188, 14, 11, 7)"),("2","9223372036854775854","(373, 14, 13, 11)"),
     ("0","9223372036854775948","(3, 0, 8, 3)")]
  -- A full batch and a scalar remainder go through the same callback.
  -- The zero head also checks compression of the argument spine.
  composed "summaries inside a map"
    ["work [] = []","work (x:xs) = g x : work xs",
     "step ((s,n),_) = (s,work [0,1,n,n+1,n+2])"] "42" "600"
    [("0","[1, 1, 1, 1, 2]","(30, 2, 25, 22)"),
     ("12","[1, 1, 233, 377, 610]","(4894, 26, 27, 24)")]
  -- The count of each child changes on every back edge. Only the
  -- outer loop needs the ordinary recurrence.
  composed "changing nested call"
    ["go 0 a = a","go k a = go (k-1) (a + g k)","step ((s,n),_) = (s,go n s)"]
    "42" "1200" [("0","42","(3, 0, 6, 3)"),("18","10986","(43761, 34, 24, 21)")]
  -- A nested output-only shortcut would corrupt the next iteration
  -- and the next record. Calls from the recurrence need real values.
  composed "exact nested state"
    ["go 0 a = a","go k a = go (k-1) ((a * a + k) % 11)",
     "walk 0 x = x","walk n x = walk (n-1) (go x n)","step ((s,n),_) = (walk n s,g s)"]
    "2" "1100"
    [("1","2","(14, 2, 9, 6)"),("2","89","(379, 18, 11, 8)"),("3","5","(41, 6, 13, 10)")]
  -- Failing the additive loop check still permits each child summary.
  composed "duplicate contribution" (accumulating "let a = g 3 in go (k-1) (a + x + a)")
    "2" "120" [("1","2","(20, 4, 8, 5)"),("0","34","(137, 14, 7, 4)")]
  composed "discarded accumulator" (accumulating "go (k-1) (g 4)")
    "2" "100" [("1","2","(28, 6, 8, 5)"),("0","8","(33, 8, 7, 4)")]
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
    (Just ["(5, 1, 5, 2)","(2003, 1, 5, 2)"])
  -- x and y survive the choice in that order. The predicate and the
  -- other operands of the recursive calls must disappear at the jump.
  suspended "branch captures"
    [ "go 0 a b = a - b", "go n a b ="
    , "  let x = a + n", "      y = b + n"
    , "      child = if n < 3 then go (n-1) x b else go (n-1) a y"
    , "  in child + x + 2*y", "step ((s,n),_) = (s,go n s 3)" ]
    "3" [("1","11"),("3","56"),("12","1472")]
    (Just ["(5, 3, 7, 4)","(9, 9, 7, 4)","(27, 36, 7, 4)"])
  -- The callee's frames go on top of the caller's pending frames.
  suspended "nested stacks"
    [ "g n decreasing n", "g n = if n < 1 then 0 else g (n-1) + n * 3"
    , "h n decreasing n", "h n = if n < 1 then 1 else h (n-1) * 2 + g n"
    , "step ((s,n),_) = (s,h n)" ]
    "3" [("1","5"),("2","19"),("5","329")]
    (Just ["(9, 2, 6, 3)","(17, 4, 7, 4)","(53, 10, 10, 7)"])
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

forExamples :: [String] -> (String -> [(String,String)] -> (Val -> Val) -> IO ()) -> IO ()
forExamples names test = do
  let dir = "examples/surface"
  files <- readSources dir
  let available = [n | (n,src) <- files,any ("step " `isPrefixOf`) (lines src)]
  forM_ (if null names then available else names) $ \name -> do
    putStrLn name
    ref <- compileFile (dir </> name <.> "tel") >>= either fail pure
    test name files (either error id . interp (cIR ref))

-- Run the standalone compiler, then link and run its actual reply.
nativeExamples :: FilePath -> [String] -> IO ()
nativeExamples compiler names = do
  unless (arch == "x86_64" && os == "linux") (fail "native examples require x86-64 Linux")
  selected <- Host.load (Host.Selection compiler Nothing)
  forExamples names $ \name files expected -> do
    reply <- selected (nativeBundle name files libraryFiles)
    unless (isZero (fstV reply)) (fail (diagnostic reply))
    let inputs = [zeroV,N 2,listV [N 1,N 3,N 5],numbers 2 1,listV [N 2,N 8],N 3,zeroV]
        advance s i = let r = expected (boundary s i) in (fstV r,r)
        answers = snd (mapAccumL advance (N 2) inputs)
    actual <- traceNative reply (N 2) (map showVal inputs)
    unless (actual == answers) (fail (name ++ " expected " ++ show answers ++ ", got " ++ show actual))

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
  , (95, ["bad_guard_char"])
  , (96, ["bad_add_overflow","bad_ann","bad_branch_fact","bad_induct","bad_induct_base",
          "bad_induct_capture","bad_induct_length","bad_induct_step","bad_integer_interval",
          "bad_integer_witness","bad_known_guard","bad_match_obligation","bad_nested_annotation",
          "bad_remainder_branch","bad_reversed_remainder","bad_text_range","bad_text_surrogate"])
  ], name <- names]

data CaseResult = Matched Int | Rejected

cases :: Runner -> [String] -> IO ()
cases run names = do
  (files,fixtures) <- Fixtures.loadFixtures names
  results <- forM fixtures $ \fixture@(Fixtures.Fixture name _ _) -> do
    putStrLn name
    let problem msg = fail (name ++ " " ++ msg)
    seed <- Fixtures.compileFixture fixture >>= either problem pure
    reply <- run (nativeBundle name files libraryFiles)
    let accepted = isZero (fstV reply)
        rejected = case (lookup name negativeTags, map row (fromListV (sndV reply))) of
          (Just tag,[(80,owner),(k,_)]) | fstV reply == N 2 && decodeText owner == name && tag == k -> pure ()
          _ -> problem ("unexpected rejection " ++ diagnostic reply)
    case seed of
      Fixtures.Rejection ->
        if accepted then problem "accepted invalid program" else rejected >> pure Rejected
      Fixtures.Program reference steps -> do
        unless accepted (problem ("unexpected rejection " ++ diagnostic reply))
        compareStream reference reply (NE.toList steps) >>= either problem (pure . Matched)
  let counts = [n | Matched n <- results]
  putStrLn ("Matched " ++ show (length counts) ++ " programs on " ++ show (sum counts) ++
            " steps, " ++ show (length [() | Rejected <- results]) ++ " rejections")

pairedChecks :: Runner -> IO ()
pairedChecks run = do
  let request mode = mode "Root" [("Root",factorial)] [("Prelude","")]
  reply <- run (request buildBundle)
  (step,cost) <- either fail pure (decodeBuild reply)
  let compareOne mode expected = do
        actual <- run (request mode) >>= either fail pure . decodeNative "nl_main"
        unless (actual == expected) (fail "paired and standalone code differ")
  compareOne nativeBundle step
  compareOne forecastBundle cost
  unless (isLeft (decodeBuild (pairV zeroV (sndV (sndV reply)))) &&
          isLeft (decodeBuild (listV (init (fromListV reply))))) (fail "accepted an incomplete build")
  reject run 90 loop
  library <- run (checkBundle "Root" [("Root","id x = x")] [("Prelude","")])
  unless (library == pairV zeroV zeroV) (fail "library check failed")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let withCompiler Nothing f = f (Host.fromStep (runImage compilerImage))
      withCompiler (Just path) f = Host.load (Host.Selection path Nothing) >>= f
      options path [] = withCompiler path (\run -> queryChecks run >> pairedChecks run >> nativeChecks run)
      options path ["--native"] = withCompiler path (\run -> pairedChecks run >> nativeChecks run)
      options path ["--queries"] = withCompiler path queryChecks
      options path ("--cases":names) = withCompiler path (\run -> cases run names)
      options path ("--typed":dir:names) = withCompiler path (\run -> typedParity run dir names)
      options _ _ = fail "expected --native, --queries, --cases [NAME ...] or --typed DIR [--rejects] [NAME ...]"
  case args of
    "--compiler":path:rest -> options (Just path) rest
    "--native-examples":exe:names -> nativeExamples exe names
    _ -> options Nothing args
