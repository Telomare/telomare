-- runghc -isrc -iexperiments/surface experiments/surface/CheckCases.hs
import StudyHosts (persistenceHost)
import StudyHosts (casesMap)
import BuilderCases
import Control.Monad (forM_, unless)
import Core.Value
import Data.List (permutations)
import Families (load)
import Persistence
import PersistenceHost
import PublicLaw
import Representation (build)
import Symbolic
import SyntaxStudy

main :: IO ()
main = do
  eq <- load (fixture "Equality")
  laws <- readStudy "modules/Edits.laws" >>= checked . uncurry parseLaws
  domain <- readStudy "modules/Edits.generated" >>= checked . uncurry parseCover
  claims <- readStudy "persistence/Resume.laws" >>= checked . uncurry parseLaws
  schema <- readStudy "persistence/Saved.surface" >>= checked . uncurry declaration
  let host = persistenceHost
  let mapper = casesMap
  direct <- readStudy "modules/Direct.surface"
  reversed <- readStudy "modules/Reversed.surface"
  library <- readStudy "cases/Library.surface"
  let supply = Just ("Equality",eq)
      edits = ["keep","set","replace"]
      setup = preparePublic edits supply laws domain schema
  -- Exercise each handler directly, independent of the storage format.
  -- Record which one ran, and in what order it received its arguments.
  forM_ [direct,reversed] $ \(path,text) -> do
    provider@(_,_,impl,_) <- checked (checkImplementation supply path text laws (Just domain))
    forM_ (permutations edits) $ \order -> do
      (cases,foldEdit) <- checked (publicCases "foldEdit" order provider)
      let handlers = map stored cases
      scope <- checked (define [] foldEdit)
      forM_ cases $ \b@(name,n) -> do
        value <- checked (build impl "x" b)
        let probe = call "foldEdit" (map var order ++ [var "e"])
        result <- checked (evaluate (("e",value):handlers ++ scope) probe)
        case result of
          Stored h xs | h == name, length xs == n,
            [x | Field x <- xs] == ["x" ++ show i | i <- [1..n]] -> pure ()
          _ -> fail ("wrong public case for " ++ name)
  putStrLn "Verified the case equations in all six handler orders on both providers"
  old <- readStudy "persistence/Direct.surface" >>= checked . prepare supply laws domain schema direct
  first <- checked (setup direct library)
  second <- checked (setup reversed library)
  forM_ [old,first,second] $ \writer ->
    forM_ [old,first,second] $ \reader -> do
      result <- checked (reconstruction writer reader)
      answers <- mapM (\claim -> checked (observations claim writer reader)) claims
      unless (null result && all null answers) (fail "incompatible edit libraries")
  putStrLn "All nine combinations reconstruct and preserve both public observations"
  legacy <- compile host old
  v1 <- compile host first
  v2 <- compile host second
  exercise "Private -> public Reversed" id legacy v2
  exercise "Public Reversed -> private" id v2 legacy
  exercise "Public Direct -> public Reversed" id v1 v2
  forM_ [first,second] $ \provider -> do
    step <- compile mapper provider
    let ns = [0..3]
        edits = [[]] ++ [[x] | x <- ns] ++ [[x,y] | x <- ns, y <- ns]
    forM_ edits $ \fields -> do
      let got = step (request (map N fields)) zeroV
          want = pairV (request (map (N . (+1)) fields)) (N 1)
      unless (got == want) (fail ("wrong map result on " ++ show fields))
  putStrLn "Mapped every public field on both providers"

  -- Ask for fewer independent handlers than the number of generators.
  let provider file spec = do
        (path,text) <- readStudy ("cases/" ++ file ++ ".surface")
        cover <- checked (parseCover file ("generated Bundle = " ++ spec))
        checked (checkImplementation Nothing path text [] (Just cover))
  aliases@(_,_,impl,_) <- provider "Alias" "single | pair"
  let choose xs = publicCases "foldBundle" xs aliases
  failure ["overlapping public cases single and pair"] (choose ["single","pair"])
  failure ["uncovered public builder pair"] (choose ["single"])
  failure ["unknown public builder secret"] (choose ["secret"])
  failure ["distinct public cases"] (choose ["pair","pair"])
  (_,foldBundle) <- checked (choose ["pair"])
  scope <- checked (define impl foldBundle)
  let probe = call "foldBundle" [var "p",call "single" [var "x"]]
  got <- checked (evaluate (("p",observe 2 []):("x",Field "x"):scope) probe >>= asBool)
  want <- checked (evaluate [("p",observe 2 []),("x",Field "x")] (call "p" [var "x",var "x"]) >>= asBool)
  unless (got == want) (fail "wrong handler for single")
  putStrLn "foldBundle p (single x) = p x x"

  overlaps <- provider "Overlap" "left | right"
  let requestCases xs = publicCases "foldBundle" xs overlaps
  failure ["overlapping public cases left and right"] (requestCases ["left","right"])
  failure ["uncovered public builder right"] (requestCases ["left"])
  failure ["uncovered public builder left"] (requestCases ["right"])
  let bad save restore = setup reversed ("Library",unlines ["import Edits","save = " ++ save,"restore = " ++ restore])
      readEdit = "foldSaved keep set replace"
      writeEdit = "foldEdit Unchanged Assigned Replaced"
  failure ["unknown name Change"] (bad writeEdit "foldSaved keep set Change")
  failure ["foldEdit argument 2","Replaced supplies"] (bad "foldEdit Unchanged Replaced Assigned" readEdit)
  failure ["cannot unify"] (bad readEdit writeEdit)
  failure ["no visible structure"] (bad "structure Edit" readEdit)

  -- A type-correct choice of handlers can still disagree with an old
  -- writer about two fields of the same type.
  swapped <- checked (setup reversed ("Swapped",unlines
    ["import Edits", "writePair x y = Replaced y x", "readPair x y = replace y x",
     "save = foldEdit Unchanged Assigned writePair", "restore = foldSaved keep set readPair"]))
  local <- checked (reconstruction swapped swapped)
  cross <- checked (reconstruction old swapped)
  failed <- mapM (\law -> checked (observations law old swapped)) claims
  unless (null local && cross == ["replace x1 x2 -> Replaced x1 x2 -> replace x2 x1"]
          && failed == [["replace"],["replace"]]) (fail "expected a field order discrepancy")
  putStrLn "Both laws detect the type-correct field swap"
