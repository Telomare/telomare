-- runghc -isrc -iexperiments/surface experiments/surface/CheckInduction.hs
import StudyHosts (inductionHost)
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families
import Induction
import PersistenceHost (readStudy,request)
import PublicLaw
import PublicView
import Surface.Syntax (Module)
import Surface.Compile
import SyntaxStudy

study :: String -> IO Source
study name = load ("experiments/surface/induction/" ++ name ++ ".surface")

execute :: Proof -> String -> ([Val] -> [Val]) -> Target -> [(String,Module)] -> IO ()
execute proof label normalize target provider = do
  pre <- checked studyPrelude
  let host = inductionHost $ case target of
        Ordinary _ -> True
        Via _ -> False
  modules <- checked (instantiate proof target)
  compiled <- checked (compileLoaded (Loaded pre (Map.fromList (("Host",host):modules ++ provider)) "Host"))
  let step = Core.evalWith True (cStep compiled)
      ns = map N [0..3]
      edits = [[]] ++ [[x] | x <- ns] ++ [[x,y] | x <- ns, y <- ns]
      bump (N x) = N ((x+1) `mod` 4)
      bump _ = error "expected natural"
      double (N x) = N ((x+x) `mod` 4)
      double _ = error "expected natural"
      bit True = N 1
      bit False = N 0
  forM_ edits $ \xs -> forM_ edits $ \ys -> do
    let s = request xs
        i = request ys
        sizes = pairV (N (nodeCount s)) (N (nodeCount i))
        result = step (pairV sizes (pairV s i))
        answers = fromListV (sndV result)
        a = normalize xs
        b = normalize ys
        same = length a == length b
        expected = map bit [same && and (zipWith (>) (map bump a) (map double b)),
                            all (not . isZero . bump) a,True,same && and (zipWith (>) a b)]
    unless (fstV result == N 1 && length answers == length (counts proof) &&
            all (\v -> fstV v == sndV v) answers && map fstV (drop 2 answers) == expected) $
      fail ("wrong law results for " ++ show (xs,ys) ++ " " ++ showVal result)
  putStrLn ("Checked six equations on 441 pairs for " ++ label)

main :: IO ()
main = do
  t <- load "experiments/surface/views/Transform.surface"
  eq <- load (fixture "Equality")
  every <- load (fixture "Every")
  hs <- study "Helpers"
  let laws name = readStudy ("induction/" ++ name ++ ".laws") >>= checked . uncurry parseLaws
      sources = [("Transform",t),("Equality",eq),("Every",every)]
  ms <- laws "Mapping"
  rs <- laws "Relations"
  proof <- checked (prove sources hs (ms ++ rs))
  unless (counts proof == [6,6,8,6,6,8]) (fail "missing induction case")
  putStrLn ("Proved all laws before loading a declaration " ++ show (counts proof))
  decl <- readFile (fixture "Edits") >>= checked . declaration "Ordinary"
  reordered <- checked (declaration "Reordered" "data Edit a = Replace a a | Keep | Set a")
  forM_ [decl,reordered] $ \d -> execute proof (show d) id (Ordinary d) []
  domain <- readStudy "modules/Edits.generated" >>= checked . uncurry parseCover
  let canonical [x] = [x,x]
      canonical xs = xs
      view label cases normalize = do
        input <- readStudy ("modules/" ++ label ++ ".surface")
        (api,body) <- checked (present (Just ("Equality",eq)) [] domain cases input)
        execute proof label normalize (Via api) body
  view "Reversed" ["keep","set","replace"] id
  view "Merged" ["keep","replace"] canonical

  first <- study "FirstOnly"
  biased <- study "Biased"
  -- The weaker operation still commutes with mapping. Only the
  -- diagonal equation here demands that both fields contribute.
  _ <- checked (prove [("Transform",t),("Every",first)] hs (take 1 (drop 1 rs)))
  failure ["Relations.laws:3","both"] (prove [("Equality",eq),("Every",first)] hs (drop 2 rs))
  failure ["Relations.laws:4","choice L R"] (prove [("Equality",biased)] hs (drop 3 rs))
  partial <- load "experiments/surface/functor/Incomplete.surface"
  let rejectLaw libs input reason = do
        claims <- checked (parseLaws "Test" input)
        failure [reason] (prove libs hs claims)
  rejectLaw [("Partial",partial)] "law x . partial identity x = x" "choice R"
  rejectLaw sources "law x . transform (identity x) x = x" "cannot unify"
  rejectLaw sources "law p x y . equal p x y = equal p y x" "field"
  rejectLaw sources "law x . every never x = False" "unit"
  rejectLaw sources "law equal x . transform identity x = x" "shadowed"
  rejectLaw sources "law p x . equal p x x = x" "cannot unify"
