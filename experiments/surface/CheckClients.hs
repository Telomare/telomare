-- runghc -isrc -iexperiments/surface experiments/surface/CheckClients.hs
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families (Source(..), load, source)
import LawClient
import PublicLaw
import Sealing
import Surface.Compile
import Surface.Syntax
import SyntaxStudy
import Unify (Ty(..))

path :: String -> FilePath
path name = "experiments/surface/modules/" ++ name

readStudy :: String -> IO String
readStudy = readFile . path

-- Independently execute the client's recogniser on each public form and
-- on a value chosen by the provider. Only the host has the private name.
exercise :: Source -> Source -> String -> String -> Expr -> IO ()
exercise eq@(Source library _) questions label input seed = do
  signature <- checked (checkLibrary eq)
  provider@(api,_) <- checked (provide [("Equality",signature)] label input)
  (m,_) <- checked (client [] "Edits" api (Rigid 0) questions)
  let probe e = call "recognised" [e,ENat 0]
      tests = [var "keep",call "set" [ENat 1],call "replace" [ENat 1,ENat 2],seed]
      result = foldr EPair (ENat 0) (map probe tests)
      step = binding "step" ["input"] (EPair (ENat 0) result)
      wrapper = Module [(noPos,"Questions"),(noPos,"@body.Edits")] [] [step]
      modules = [("Questions",m),("Equality",library),("Host",wrapper)] ++ link "Edits" provider
      expected = listV [N 1,N 1,N 1,if label == "Extended" then N 0 else N 1]
  pre <- checked studyPrelude
  compiled <- checked (compileLoaded (Loaded pre (Map.fromList modules) "Host"))
  let actual = sndV (Core.evalWith True (cStep compiled) (pairV (N 1) (N 1)))
  unless (actual == expected) (fail (label ++ " recogniser gave " ++ showVal actual))
  putStrLn (label ++ " recognised " ++ show (map (not . isZero) (fromListV actual)))

main :: IO ()
main = do
  eq <- load (fixture "Equality")
  let provider = publish ("Equality",eq)
      loadLaws file = readStudy file >>= checked . parseLaws (path file)
  laws <- loadLaws "Edits.laws"
  goals <- loadLaws "Questions.laws"
  questions <- load (path "Questions.surface")
  cover <- readStudy "Edits.cover" >>= checked . parseCover (path "Edits.cover")
  let known = replicate 4 (Proved 1)
      blocked = map (Open . ("no public coverage for " ++)) ["e","e","e f"]
      check label api expected = do
        outcomes <- checked (checkClaims "Edits" api questions goals)
        putStrLn (label ++ " " ++ show outcomes)
        unless (outcomes == known ++ expected) (fail "unexpected proof results")
  forM_ [("Direct",var "Keep"),("Permuted",var "Idle"),
         ("Reversed",call "Write" [ENat 0,ENat 1]),("Extended",var "Reset")] $
    \(name,seed) -> do
      input <- readStudy (name ++ ".surface")
      let verify = provider name input laws
      api <- checked (verify Nothing)
      check name api blocked
      case name of
        "Reversed" -> failure ["set repeats or drops a field"] (verify (Just cover))
        "Extended" -> failure ["cannot establish coverage of Reset"] (verify (Just cover))
        _ -> do
          complete <- checked (verify (Just cover))
          check (name ++ " with coverage") complete [Proved 3,Proved 3,Proved 9]
      exercise eq questions name input seed
  merged <- readStudy "Merged.surface"
  failure ["law fails"] (provider "Merged" merged laws Nothing)

  -- Omit one equation but retain the entire implementation and coverage.
  -- The checker must not look through the interface to recover the answer.
  direct <- readStudy "Direct.surface"
  let certify ls = checked (provider "Direct" direct ls (Just cover))
      query api text = do
        claims <- checked (parseLaws "Claim" text)
        checked (checkClaims "Edits" api questions claims)
      expect label wanted action = do
        result <- action
        unless (result == wanted) (fail (label ++ " gave " ++ show result))
        putStrLn (label ++ " " ++ show result)
  partial <- certify (take 5 laws ++ drop 6 laws)
  expect "missing law" [Open "cannot establish equalEdit p (set x) (replace x y) = False"] $
    query partial "law p x y . equalEdit p (set x) (replace x y) = False"
  complete <- certify laws
  expect "arbitrary predicates need not be reflexive"
    [Open "when e = set e.1, cannot establish p e.1 e.1 = True"] $
    query complete "law p e . equalEdit p e e = True"
  -- One repeated variable cannot match two independent unknowns.
  diagonal <- checked (parseLaws "Diagonal" "law p x . equalEdit p (set x) (set x) = p x x")
  restricted <- certify diagonal
  expect "shared argument" [Proved 1] $
    query restricted "law q y . equalEdit q (set y) (set y) = q y y"
  expect "different arguments" [Open "cannot establish equalEdit q (set x) (set y) = q x y"] $
    query restricted "law q x y . equalEdit q (set x) (set y) = q x y"
  private <- checked (parseLaws "Claim" "law e . sameForm e Keep = True")
  failure ["unknown name Keep"] (checkClaims "Edits" complete questions private)
  forM_ [("covers Edit = keep | set","coverage of Replace"),
         ("covers Edit = keep | Set","expected public operations"),
         ("covers Edit = keep | keep","duplicate coverage"),
         ("covers Edit = keep | equalEdit","not a polymorphic builder"),
         ("covers Edit = keep | set | replace | hidden","unknown public operation")] $
    \(claim,reason) -> failure [reason] $ do
      requested <- parseCover "Cover" claim
      provider "Direct" direct laws (Just requested)

  -- A different module, observer and number of arguments.
  every <- load (fixture "Every")
  let boxes = unlines ["export (Box, empty, box, allBox)", "import Every",
                       "data Box a = Empty | Full a", "empty = Empty",
                       "box = Full", "allBox = every (structure Box)"]
  boxLaws <- checked (parseLaws "Box" (unlines
    ["law q . allBox q empty = True","law q a . allBox q (box a) = q a"]))
  boxCover <- checked (parseCover "Cover" "covers Box = empty | box")
  api <- checked (publish ("Every",every) "Box" boxes boxLaws (Just boxCover))
  uses <- source "UsesBox" "import Boxes\nalways x = True"
  claim <- checked (parseLaws "Claim" "law b . allBox always b = True")
  expect "unary observation" [Proved 2] (checked (checkClaims "Boxes" api uses claim))
  putStrLn "Client law checks passed"
