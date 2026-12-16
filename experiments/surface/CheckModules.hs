-- runghc -isrc -iexperiments/surface experiments/surface/CheckModules.hs
import Control.Monad (forM, forM_, unless)
import qualified Data.Map as Map
import qualified Core.Eval as Core
import Core.Value
import Families
import Scope
import Sealing
import Surface.Compile
import Surface.Parser
import Surface.Syntax
import SyntaxStudy
import Unify

path :: String -> FilePath
path name = "experiments/surface/modules/" ++ name ++ ".surface"

-- Check both clients under one opening, before supplying the implementation.
-- Only the selected entry points must have the host's concrete signatures.
clients :: Libraries -> Public -> Source -> Source -> Either String [(String,Module)]
clients libs api example comparison = do
  let check name src wanted = client libs "Edits" api (Rigid 0) src >>= \(m,env) ->
        case lookup name env of
          Nothing -> Left ("missing " ++ name)
          Just t -> run (t >>= unify wanted) >> pure m
      three x = prod x (prod x x)
  c <- check "example" example (nat ~> nat ~> prod bool bool)
  t <- check "trial" comparison (nat ~> nat ~> nat ~> nat ~> three (three bool))
  pure [("Client",c),("Comparison",t)]

-- Reusing the same public signature does not unify two independent
-- openings. An alias of one opening does share its identity.
sharing :: Public -> IO ()
sharing api = do
  let operation scope x = maybe (reject x) id (lookup x (enter (domainOf scope) api))
      compareWith s t = do
        cmp <- operation s "equalEdit"
        value <- operation t "keep"
        cmpNat <- apply cmp (nat ~> nat ~> bool)
        result <- apply cmpNat value >>= flip apply value
        pure (simple result)
  expect "alias" bool (run (signature <$> hide (\s -> compareWith s s)))
  failure ["cannot unify"] (run (hide (\s -> hide (compareWith s))))
  failure ["private domain escapes"] (run (hide (\s -> simple <$> operation s "keep")))

-- The public comparison law, in constructor order keep, set, replace.
-- The field callback has four independent answers on the two left and
-- two right fields. There are no symmetry or reflexivity assumptions.
triple :: Val -> Val -> Val -> Val
triple x y z = pairV x (pairV y z)

matrix :: Bool -> Bool -> Val
matrix ac bd =
  let no = zeroV
      yes = N 1
      bit b = if b then yes else no
  in triple (triple yes no no)
            (triple no (bit ac) no)
            (triple no no (bit (ac && bd)))

execute :: [(String,Module)] -> (String,(Public,Module)) -> IO ()
execute modules (label,provider) = do
  pre <- checked studyPrelude
  wrapper <- checked (parseModule "Wrapper" (unlines
    ["import Client", "import Comparison",
     "step (_, (s, ((ac,ad),(bc,bd)))) = (s, (example ac ad, trial ac ad bc bd))",
     "step _ = (0,0)"]))
  let program = Loaded pre (Map.fromList (link "Edits" provider ++ ("Wrapper",wrapper):modules)) "Wrapper"
  compiled <- checked (compileLoaded program)
  let evaluate = Core.evalWith True (cStep compiled)
      inputs = [(a,b,c,d) | a <- bits, b <- bits, c <- bits, d <- bits]
      bits = [zeroV,N 1]
  failures <- forM inputs $ \sample@(a,b,c,d) -> do
    let input = pairV (pairV a b) (pairV c d)
        args = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
        result = sndV (evaluate args)
        example = fstV result
        actual = sndV result
        expected = matrix (not (isZero a)) (not (isZero d))
        collision = if label == "Merged" then N 1 else zeroV
    unless (example == pairV collision (if a == b then N 1 else zeroV)) $
      fail (label ++ " wrong client result on " ++ show sample ++ " " ++ showVal example)
    pure (actual /= expected)
  let count = length (filter id failures)
  putStrLn (label ++ " disagrees with the public comparison law on " ++ show count ++ " of 16 tables")
  unless (count == (if label == "Merged" then 6 else 0)) $
    fail (label ++ " unexpected law check")

main :: IO ()
main = do
  let names = ["Equality","Every"]
  libraries <- mapM (load . fixture) names
  libs <- zip names <$> mapM (checked . checkLibrary) libraries
  let provider file = readFile (path file) >>= checked . provide libs (path file)
  (api,direct) <- provider "Direct"
  putStr (describe api)
  sharing api
  others <- forM ["Reversed","Merged"] $ \label -> do
    (other,m) <- provider label
    unless (api == other) (fail ("different interface for " ++ label))
    pure (label,(other,m))
  example <- load (path "Client")
  comparison <- load (path "Comparison")
  checkedClients <- checked (clients libs api example comparison)
  let libraryModules = [(name,m) | (name,Source m _) <- zip names libraries]
      modules = checkedClients ++ libraryModules
  mapM_ (execute modules) (("Direct",(api,direct)):others)

  inspect <- load (path "Inspect")
  let use p = client libs "Edits" p (Rigid 0)
  failure ["no visible structure for Edit"] (use api inspect)
  forM_ ["Keep","Change","equal"] $ \name -> do
    bad <- source "Private" ("import Edits\nbad = " ++ name)
    failure ["unknown name " ++ name] (use api bad)
  let testProvider header body = provide libs "Test"
        (unlines ["export (Edit, " ++ header ++ ")","data Edit a = Set a",body])
  forM_ ["leak = structure Edit","leak f = f (structure Edit)"] $ \body ->
    failure ["private structure Edit escapes through leak"] (testProvider "leak" body)
  failure ["undefined export missing"] (testProvider "missing" "set = Set")
  failure ["duplicate export"] (testProvider "set, set" "set = Set")
  (closed,_) <- checked (testProvider "set" "set = Set")
  failure ["no visible structure for Edit"] (use closed inspect)
  opened@(open,_) <- checked (testProvider "structure Edit, set" "set = Set")
  (inspector,env) <- checked (use open inspect)
  case lookup "test" env of
    Just actual -> expect "explicit structural export" bool (run actual)
    Nothing -> fail "missing test"
  pre <- checked studyPrelude
  wrapper <- checked (parseModule "Open" "import Inspect\nstep _ = (0,test)")
  let public = link "Edits" opened ++ [("Inspect",inspector),("Open",wrapper)]
  compiled <- checked (compileLoaded (Loaded pre (Map.fromList (public ++ libraryModules)) "Open"))
  unless (sndV (Core.evalWith True (cStep compiled) zeroV) == N 1) $
    fail "explicit structural export did not execute"
  putStrLn "Explicit structural export checked and executed"
