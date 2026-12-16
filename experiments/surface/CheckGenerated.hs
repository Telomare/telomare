-- runghc -isrc -iexperiments/surface experiments/surface/CheckGenerated.hs
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families (Source(..),load,source)
import LawClient
import PublicLaw
import Sealing
import Surface.Compile
import Surface.Parser
import Surface.Syntax
import SyntaxStudy
import Unify (Ty(..))

path :: String -> FilePath
path name = "experiments/surface/modules/" ++ name

-- Only the verified provider body is linked. The test host chooses a
-- predicate and decodes two naturals. All uses of Edit are in the client.
compile :: Source -> Source -> (Verified,Module) -> IO Compiled
compile (Source library _) trial (verified,body) = do
  let (api,_,_) = facts verified
  (m,_) <- checked (client [] "Edits" api (Rigid 0) trial)
  pre <- checked studyPrelude
  wrapper <- checked (parseModule "Host" (unlines
    ["import Trial",
     "step (_, (s, (x,y))) = if Nat x && Nat y then (s,trial (>) x y) else (s,0)",
     "step _ = (0,0)"]))
  let modules = [("Host",wrapper),("Trial",m),("Equality",library)] ++ link "Edits" (api,body)
  checked (compileLoaded (Loaded pre (Map.fromList modules) "Host"))

exercise :: Bool -> Compiled -> IO ()
exercise bothCopies compiled = do
  let evaluate = Core.evalWith True (cStep compiled)
      output x y =
        let input = pairV x y
            args = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
        in sndV (evaluate args)
      bit b = if b then N 1 else zeroV
  forM_ [(x,y) | x <- [0..3], y <- [0..3]] $ \(x,y) -> do
    let expected = pairV (N 1) (bit (not bothCopies || y <= x))
    unless (output (N x) (N y) == expected) $
      fail ("unexpected trial on " ++ show (x,y))
  unless (output (pairV (N 1) zeroV) zeroV == zeroV) (fail "accepted non-numeral")
  let result = output zeroV (N 1)
  putStrLn ("trial (>) 0 1 = " ++ show (not (isZero (fstV result)),not (isZero (sndV result))))

main :: IO ()
main = do
  eq <- load (fixture "Equality")
  let lawsFrom file = readFile (path file) >>= checked . parseLaws (path file)
      coverFrom file = readFile (path file) >>= checked . parseCover (path file)
  laws <- lawsFrom "Edits.laws"
  goals <- lawsFrom "Questions.laws"
  questions <- load (path "Questions.surface")
  claim <- lawsFrom "Rejection.laws"
  trial <- load (path "Rejection.surface")
  generated <- coverFrom "Edits.generated"
  whole <- coverFrom "Edits.cover"
  let seal name input = publishWithBody (Just ("Equality",eq)) name input laws
      check name input = seal name input (Just generated)
      verify name verified = do
        results <- checked (checkClaims "Edits" verified questions goals)
        unless (results == replicate 4 (Proved 1) ++ [Proved 3,Proved 3,Proved 9]) $
          fail (show results)
        putStrLn (name ++ " passed all seven client claims")
  forM_ ["Direct","Permuted","Reversed","Extended"] $ \name -> do
    input <- readFile (path (name ++ ".surface"))
    (verified,_) <- checked (check name input)
    verify name verified

  good <- readFile (path "Duplicated.surface")
  bad <- readFile (path "Unchecked.surface")
  failure ["set repeats or drops a field"] (seal "Duplicated" good (Just whole))
  valid@(verified,_) <- checked (check "Duplicated" good)
  verify "Duplicated" verified
  proofs <- checked (checkClaims "Edits" verified trial claim)
  unless (proofs == [Proved 3]) (fail (show proofs))
  putStrLn "Rejection law proved in three public cases"
  unchecked <- checked (seal "Duplicated" good Nothing)
  compiled <- compile eq trial valid
  baseline <- compile eq trial unchecked
  unless (cStep compiled == cStep baseline) (fail "proof changed executable code")
  exercise False compiled

  failure ["restore result","Write arg1 arg2"] (check "Unchecked" bad)
  raw@(rawAPI,_) <- checked (seal "Unchecked" bad Nothing)
  open <- checked (checkClaims "Edits" rawAPI trial claim)
  unless (open == [Open "no public coverage for e"]) (fail (show open))
  compile eq trial raw >>= exercise True

  -- The law file does not mention these exports. Each still needs a proof.
  let extra exportName equation = unlines
        ["export (Edit, keep, set, replace, equalEdit, " ++ exportName ++ ")",
         "import Equality",
         "data Edit a = Change a a | Idle | Write a a | Reset",
         "keep = Idle", "set x = Write x x", "replace x y = Change y x",
         "equalEdit = equal (structure Edit)", "scratch = Write", equation]
      reject name equation reasons =
        failure reasons (check "Boundary" (extra name equation))
  reject "decode" "decode = scratch" ["decode result","Write arg1 arg2"]
  reject "store" "store x y = (set x, scratch x y)" ["store result.second","Write arg1 arg2"]
  reject "send" "send k x y = k (scratch x y)" ["callback arg1 argument","Write arg2 arg3"]
  reject "expose" "expose x k = k (scratch x)" ["callback arg2 argument","Write arg1 arg2.arg1"]
  reject "defaultEdit" "defaultEdit = Reset" ["defaultEdit result","Reset"]
  reject "structure Edit" "private x = set x" ["cannot expose the private structure"]
  forM_ ["copy x = scratch x x","copy x = Change x x","copy x k = k (scratch x x)",
         "copy k = k set","copy x = (set x, scratch x x)"] $ \body -> do
    _ <- checked (check "Boundary" (extra "copy" body))
    pure ()
  let (api,_,_) = facts verified
  bypass <- source "Bypass" "import Edits\nforge x y = Write x y"
  failure ["unknown name Write"] (client [] "Edits" api (Rigid 0) bypass)
  -- No import, comparison operation or equations are needed for closure.
  duplicate <- checked (parseCover "Copies" "generated Copy = copy")
  let copies body = publishWithBody Nothing "Copies"
        (unlines ["export (Copy, copy, load)", "data Copy a = Both a a",
                  "copy x = Both x x",body]) [] (Just duplicate)
  _ <- checked (copies "load x y = Both y y")
  failure ["load result","Both arg1 arg2"] (copies "load = Both")
  putStrLn "Generated-domain boundary checks passed"
