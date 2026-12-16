-- Run from the repository root. See surface-success.md.
import StudyHosts (guardedHost)
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families (Source(..), load)
import OrderLaw (checkOrder)
import PersistenceHost (readStudy)
import PublicLaw (parseLaws)
import Sealing (provide,link)
import Success
import Surface.Compile
import Surface.Parser (parseModule)
import Surface.Syntax (Module)
import SyntaxStudy (checked, failure, checkLibrary, studyPrelude)

-- Recheck each implementation against its promised interface and compile
-- the original modules. The proof predicate is never linked.
original :: Module -> Source -> String -> Contract -> Module -> Module -> Either String Compiled
original host lib@(Source library _) provider contract policy client = do
  accepts contract policy
  prelude <- studyPrelude
  signature <- checkLibrary lib
  impl <- provide [("Equality",signature)] "Edits" provider
  let modules = link "Edits" impl ++ [("Equality",library),("Host",host),
                                      ("Policy",policy),("Client",client)]
  compileLoaded (Loaded prelude (Map.fromList modules) "Host")

execute :: Either String Compiled -> (Integer -> Bool) -> IO ()
execute program expected = do
  compiled <- checked program
  let step = Core.evalWith True (cStep compiled)
  forM_ [0..32] $ \x -> do
    let input = N x
        sizes = pairV (N (nodeCount zeroV)) (N (nodeCount input))
        result = step (pairV sizes (pairV zeroV input))
    unless (result == pairV zeroV (if expected (toInteger x) then N 1 else zeroV))
      (fail ("unexpected result on " ++ show x))

main :: IO ()
main = do
  let readModule name = readStudy ("success/" ++ name ++ ".surface") >>= checked . uncurry parseModule
      readProvider name = snd <$> readStudy ("modules/" ++ name ++ ".surface")
      parse text = checked (parseModule "Test" text)
      predicate body = parse ("factor n d requires d > 0\nfactor n d = " ++ body)
      trial args = parse ("import Edits\nimport Policy\ntrial x = equalEdit factor " ++ args)
      denied = failure ["precondition of factor"]
  factor <- readModule "Factor"
  larger <- readModule "Larger"
  includesZero <- readModule "IncludesZero"
  client <- readModule "Client"
  let host = guardedHost

  -- Inference has no observer or client argument.
  contract <- checked (infer factor)
  let requirement = "factor a b requires (b > 0)"
  putStrLn (describe contract)
  unless (describe contract == requirement ++ " ensures \\ok -> if ok then (a > 0) else True")
    (fail "wrong success condition")
  checked (accepts contract larger)
  failure ["postcondition of @published"] (accepts contract includesZero)
  weak <- checked (infer includesZero)
  unless (describe weak == requirement) (fail "zero is a multiple of every positive divisor")
  checked (accepts (forget contract) includesZero)
  broken <- predicate "mod n 0 == 0"
  failure ["precondition of mod"] (infer broken)
  invalid <- parse "factor n d requires mod n d == 0\nfactor n d = True"
  failure ["precondition of mod"] (infer invalid)
  narrowed <- parse "factor a b requires b > 1\nfactor a b = a > b"
  failure ["precondition of factor"] (accepts contract narrowed)
  symmetric <- parse "factor x y requires x == y\nfactor x y = True"
  redundant <- checked (infer symmetric)
  unless (describe redundant == "factor a b requires (a == b)") (fail "redundant result fact")

  -- Independent verification of the comparison.
  eq <- load "experiments/surface/syntax/Equality.surface"
  backwards <- load "experiments/surface/use/RightFirst.surface"
  direct <- readProvider "Direct"
  permuted <- readProvider "Permuted"
  laws <- readStudy "modules/Edits.laws" >>= checked . uncurry parseLaws
  let certify lib provider = checked (checkOrder ("Equality",lib) "Edits" provider laws)
      check api c = checkTrial ("Edits",api) ("Policy",c)
  api <- certify eq direct
  checked (check api contract client)
  denied (check api (forget contract) client)
  denied (check api weak client)
  -- Strength comes from arithmetic, not a syntactic test in the body.
  shifted <- checked (infer narrowed)
  shiftedTrial <- trial "(replace x 12) (replace 2 x)"
  checked (check api shifted shiftedTrial)
  denied (check api (forget shifted) shiftedTrial)
  -- This client works with divisibility but another valid implementation
  -- answers True at (3,2), exposing the zero in the next position.
  private <- trial "(replace 3 12) (replace 2 0)"
  denied (check api contract private)
  execute (original host eq direct contract factor private) (const False)
  other <- predicate "n > d"
  checked (accepts contract other)
  denied (original host eq direct contract other private)
  safe <- trial "(replace x 12) (replace 1 2)"
  checked (check api weak safe)
  illegal <- trial "(replace 0 12) (replace 0 1)"
  denied (check api contract illegal)
  strict <- trial "(replace x (mod 12 x)) (replace 1 1)"
  failure ["precondition of mod"] (check api contract strict)
  reverseLaw <- readStudy "guarded/Reverse.laws" >>= checked . uncurry parseLaws
  reversed <- checked (checkOrder ("Equality",backwards) "Edits" direct reverseLaw)
  denied (check reversed contract client)

  forM_ [(eq,direct),(backwards,permuted)] $ \(lib,provider) -> do
    verified <- certify lib provider
    checked (check verified contract client)
    execute (original host lib provider contract factor client) (\x -> x > 0 && mod 12 x == 0)
    execute (original host lib provider contract larger client) (\x -> x > 1 && 12 > x)
  putStrLn "Inferred and checked the success condition. Ran four combinations of private modules."
