-- runghc -isrc -iexperiments/surface experiments/surface/CheckViews.hs
import StudyHosts (viewsHost)
import Control.Monad (forM_, unless)
import Core.Value
import qualified Core.Eval as Core
import Data.Char (ord)
import qualified Data.Map as Map
import Families
import PersistenceHost (readStudy,request)
import Surface.Compile
import Surface.Syntax
import PublicLaw
import PublicView
import SyntaxStudy
import Unify

viewFile :: String -> FilePath
viewFile x = "experiments/surface/views/" ++ x ++ ".surface"

-- Compare the evaluated client to a reference on public constructor
-- labels and ordered lists of fields. The input encoding is fixed by Host.
exercise :: String -> [String] -> ([Val] -> [Val]) -> [(String,Module)] -> IO ()
exercise name labels normalize modules = do
  pre <- checked studyPrelude
  let host = viewsHost
  compiled <- checked (compileLoaded (Loaded pre (Map.fromList (("Host",host):modules)) "Host"))
  let step = Core.evalWith True (cStep compiled)
      ns = map N [0..3]
      inputs = [[]] ++ [[x] | x <- ns] ++ [[x,y] | x <- ns, y <- ns]
      bit True = N 1
      bit False = N 0
      bump (N n) = N ((n+1) `mod` 4)
      bump _ = error "expected natural"
      text = listV . map (N . fromIntegral . ord)
  forM_ inputs $ \a -> forM_ inputs $ \b -> do
    let s = request a
        i = request b
        sizes = pairV (N (nodeCount s)) (N (nodeCount i))
        got = sndV (step (pairV sizes (pairV s i)))
        x = normalize a
        y = normalize b
        width = length x
        leading = case x of
          [] -> zeroV
          v:_ -> v
        want = pairV (pairV (N (fromIntegral width)) leading) (pairV (text (labels !! width))
               (pairV (bit (x == y)) (bit (map bump x == y))))
    unless (got == want) $
      fail (name ++ " " ++ show (a,b) ++ " got " ++ showVal got ++ " expected " ++ showVal want)
  putStrLn (name ++ " passed " ++ show (length inputs ^ (2::Int)) ++ " pairs")

main :: IO ()
main = do
  eq <- load (fixture "Equality")
  let names = ["Weight","Label","Transform","First"]
  libs <- mapM (load . viewFile) names
  signatures <- mapM (checked . checkLibrary) (eq:libs)
  let library = zip ("Equality":names) signatures
      modules = [(name,m) | ((name,_),Source m _) <- zip library (eq:libs)]
  unless (signatures == [("equal",index ~> index ~> bool),("weight",index ~> nat),
                         ("label",index ~> txt),("transform",index ~> index),("first",index ~> nat)]) $
    fail "incorrect operation families"
  laws <- readStudy "modules/Edits.laws" >>= checked . uncurry parseLaws
  domain <- readStudy "modules/Edits.generated" >>= checked . uncurry parseCover
  let edits = ["keep","set","replace"]
      prepare = present (Just ("Equality",eq)) laws domain edits
  direct <- readStudy "modules/Direct.surface"
  reversed <- readStudy "modules/Reversed.surface"
  (api,first) <- checked (prepare direct)
  (api2,second) <- checked (prepare reversed)
  unless (api == api2) (fail "changed public interface")
  src <- load (viewFile "Client")
  (client,env) <- checked (checkViewClient library api src)
  let a = U 0
      d = Bin "app" (Rigid 0) a
      rel t = t ~> t ~> bool
      expected = [("width",d ~> nat),("title",(a ~> txt) ~> d ~> txt),
                  ("leading",(a ~> nat) ~> d ~> nat),("same",rel a ~> rel d),
                  ("change",(a ~> a) ~> d ~> d)]
  forM_ expected $ \(name,t) -> case lookup name env of
    Just ty -> expect name t (run ty)
    _ -> fail ("missing " ++ name)
  decl <- readFile (fixture "Edits") >>= checked . declaration "Ordinary"
  ordinary <- load (viewFile "Ordinary") >>= checked . checkClient ("Edits",decl) library
  exercise "Ordinary data" ["Keep","Set","Replace"] id
    (("Client",fst ordinary):("Edits",lowerDecl decl):modules)
  let runClient name provider = exercise name edits id (("Client",client):provider ++ modules)
  runClient "Direct" first
  runClient "Reversed" second

  -- An alternative ordering is a public signature change even when the
  -- five particular operations used by this program give the same answers.
  let offer = present (Just ("Equality",eq))
  (other,_) <- checked (offer laws domain (reverse edits) direct)
  unless (other /= api) (fail "lost the public order of alternatives")
  let bad term reason = do
        candidate <- source "Bad" (unlines
          ["import Edits","import Views","import Weight","import Transform",
           "one x = 1","positive x = x > 0","bad = " ++ term])
        failure [reason] (checkViewClient library api candidate)
  bad "transform (structure View) positive" "positive supplies"
  bad "structure Edit" "no visible structure"
  bad "Write" "unknown name Write"
  bad "weight (structure View) one (set 0)" "cannot unify"
  bad "project (project keep)" "cannot unify"
  bad "rebuild (set 0)" "cannot unify"

  -- Merged fails the old comparison laws. Check only its generation
  -- claim here so the independent case-selection check is exercised.
  merged <- readStudy "modules/Merged.surface"
  failure ["overlapping public cases set and replace"] (offer [] domain edits merged)
  (smaller,collapsed) <- checked (offer [] domain ["keep","replace"] merged)
  unless (smaller /= api) (fail "lost the change of public shape")
  (client2,_) <- checked (checkViewClient library smaller src)
  let canonical [x] = [x,x]
      canonical xs = xs
  exercise "Merged with two cases" edits canonical (("Client",client2):collapsed ++ modules)
