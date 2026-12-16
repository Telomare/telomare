-- runghc -isrc -iexperiments/surface experiments/surface/CheckFunctor.hs
import StudyHosts (functorHost)
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families
import FunctorLaw
import IndexedFamily
import PersistenceHost (readStudy,request)
import PublicLaw
import PublicView
import Surface.Compile
import Surface.Syntax
import SyntaxStudy
import Unify

fixtureSource :: String -> IO Source
fixtureSource name = load ("experiments/surface/functor/" ++ name ++ ".surface")

-- Smoke test the actual linked code separately from the symbolic proof.
execute :: String -> [(String,Module)] -> IO ()
execute name modules = do
  pre <- checked studyPrelude
  let host = functorHost
  program <- checked (compileLoaded (Loaded pre (Map.fromList (("Host",host):modules)) "Host"))
  let step = Core.evalWith True (cStep program)
      ns = map N [0..3]
      inputs = [[]] ++ [[x] | x <- ns] ++ [[x,y] | x <- ns, y <- ns]
      bit x = if isZero x then N 0 else N 1
      runEdit xs =
        let i = request xs
        in step (pairV (pairV zeroV (N (nodeCount i))) (pairV zeroV i))
  forM_ inputs $ \xs -> do
    let response = runEdit xs
        result = sndV response
        original = fstV (fstV result)
        expected = fstV (fstV (sndV (runEdit (map bit xs))))
    unless (fstV response == N 1 && fstV result == pairV original original &&
            sndV result == pairV expected expected) $
      fail (name ++ " broke a mapping law on " ++ show xs)
  putStrLn (name ++ " passed " ++ show (length inputs) ++ " edits")

main :: IO ()
main = do
  transform <- load "experiments/surface/views/Transform.surface"
  proof <- checked (certify transform)
  putStrLn "Verified mapping equations for unit, both, choice L, choice R and named"

  -- No declaration has been inspected yet.
  partial <- fixtureSource "Incomplete"
  expect "partial still has the mapping type" ("partial",Index 0 ~> Index 1)
    (checkLibraryWith inferIndexed partial)
  failure ["choice R","uncovered"] (certify partial)
  twice <- load "experiments/surface/mapping/Twice.surface"
  failure ["independent result domain"] (certify twice)

  plain <- fixtureSource "Plain"
  decl <- readFile (fixture "Edits") >>= checked . declaration "Edits"
  checked (onData proof decl "fmap" plain) >>= execute "Ordinary"
  let client body = source "Client" (unlines ["import Edits","import Transform",body])
  constant <- client "fmap f x = Keep"
  failure ["identity"] (onData proof decl "fmap" constant)
  shadow <- client "transform f x = x\nfmap = transform"
  failure ["shadowed proof binding"] (onData proof decl "fmap" shadow)
  wrong <- client "fmap = transform (structure Edit) (==)"
  failure ["cannot unify"] (onData proof decl "fmap" wrong)

  -- A different client, a single alternative, and a longer product.
  batch <- checked (declaration "Batch" "data Batch a = Pack a a a a")
  alias <- client "convert = transform (structure Batch)\nmapBatch f x = convert f x"
  _ <- checked (onData proof batch "mapBatch" alias)

  eq <- load (fixture "Equality")
  laws <- readStudy "modules/Edits.laws" >>= checked . uncurry parseLaws
  domain <- readStudy "modules/Edits.generated" >>= checked . uncurry parseCover
  let provider label obligations selection = readStudy ("modules/" ++ label ++ ".surface") >>=
        checked . present (Just ("Equality",eq)) obligations domain selection
      edits = ["keep","set","replace"]
      runView label use modules = execute label (use ++ modules ++ [("Equality",body)])
      Source body _ = eq
  (api,direct) <- provider "Direct" laws edits
  (other,reversed) <- provider "Reversed" laws edits
  unless (api == other) (fail "changed interface")
  via <- fixtureSource "Via"
  use <- checked (onView proof api "fmap" via)
  runView "Direct" use direct
  runView "Reversed" use reversed
  (smaller,merged) <- provider "Merged" [] ["keep","replace"]
  reduced <- checked (onView proof smaller "fmap" via)
  runView "Merged with two public cases" reduced merged
  leak <- source "Leak" (unlines ["import Edits","import Views","import Transform",
    "fmap = transform (structure Edit)"])
  failure ["no visible structure"] (onView proof api "fmap" leak)
