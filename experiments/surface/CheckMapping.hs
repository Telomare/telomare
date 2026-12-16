-- runghc -isrc -iexperiments/surface experiments/surface/CheckMapping.hs
import StudyHosts (mappingHost)
import Control.Monad (foldM, forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families
import IndexedFamily
import PersistenceHost (readStudy,request)
import PublicLaw
import PublicView
import Representation (build,image)
import Surface.Compile
import Surface.Syntax
import Symbolic
import SyntaxStudy
import Unify

mapping :: String -> IO Source
mapping name = load ("experiments/surface/mapping/" ++ name ++ ".surface")

-- The caller chooses independent fields. Neither the field types nor
-- the result type may leak a second declaration or the intermediate view.
signatureOf :: Env -> String -> Either String Ty
signatureOf env x = maybe (Left ("missing " ++ x)) run (lookup x env)

-- Check the actual specialized equations on symbolic, ordered fields.
-- A prefix records a call to an arbitrary total field function.
lawsFor :: Values -> [(String,Int)] -> Either String ()
lawsFor scope cases = forM_ cases $ \b@(name,_) -> do
  let action prefix = Function $ \v -> case v of
        Field x -> pure (Field (prefix ++ x))
        _ -> Left "field callback received a structured value"
      mapped prefix x = evaluate (("f",action prefix):("x",x):scope)
                                (call "fmap" [var "f",var "x"])
      agree label x y = do
        before <- image x
        after <- image y
        unless (before == after) (Left (label ++ " failed on " ++ name))
  x <- build scope "x" b
  expected <- build scope "fx" b
  fx <- mapped "f" x
  mapped "" x >>= agree "identity" x
  agree "public argument order" expected fx
  composed <- mapped "gf" x
  mapped "g" fx >>= agree "composition" composed

exercise :: String -> Ty -> [(String,Module)] -> (Module,Env) -> Values -> IO ()
exercise label owner modules (client,env) scope = do
  let edit = Bin "app" owner
      a = U 0
      b = U 1
      mappingType = (a ~> b) ~> edit a ~> edit b
      relatedType = (a ~> b ~> bool) ~> edit a ~> edit b ~> bool
  expect "fmap" mappingType (signatureOf env "fmap")
  expect "related" relatedType (signatureOf env "related")
  probe <- mapping "Probe"
  (probeModule,answers) <- checked (checkDefinitions Nothing [] env probe)
  expect "mask" (edit nat ~> edit bool) (signatureOf answers "mask")
  expect "bits" (edit nat ~> edit nat) (signatureOf answers "bits")
  expect "trial" (edit nat ~> edit nat ~> prod bool bool) (signatureOf answers "trial")
  let cases = [("keep",0),("set",1),("replace",2)]
  checked (foldM define scope (modDefs client) >>= flip lawsFor cases)
  pre <- checked studyPrelude
  let host = mappingHost
  let program = ("Host",host):("Client",client):("Probe",probeModule):modules
  compiled <- checked (compileLoaded (Loaded pre (Map.fromList program) "Host"))
  let step = Core.evalWith True (cStep compiled)
      ns = map N [0..3]
      inputs = [[]] ++ [[x] | x <- ns] ++ [[x,y] | x <- ns, y <- ns]
      bit True = N 1
      bit False = N 0
      mask = map (bit . not . isZero)
  forM_ inputs $ \xs -> forM_ inputs $ \ys -> do
    let x = request xs
        y = request ys
        sizes = pairV (N (nodeCount x)) (N (nodeCount y))
        got = sndV (step (pairV sizes (pairV x y)))
        expected = pairV (bit (mask xs == mask ys)) (bit (mask xs == ys))
    unless (got == expected) (fail (label ++ " wrong mapping on " ++ show (xs,ys)))
  putStrLn (label ++ " passed the symbolic equations and 441 pairs")

main :: IO ()
main = do
  eq <- load (fixture "Equality")
  transform <- load "experiments/surface/views/Transform.surface"
  twice <- mapping "Twice"
  triple <- mapping "Triple"
  weight <- load "experiments/surface/views/Weight.surface"
  let check = checkLibraryWith inferIndexed
      a = Index 0
      b = Index 1
  expect "transform" ("transform",a ~> b) (check transform)
  expect "heterogeneous equality" ("equal",a ~> b ~> bool) (check eq)
  expect "shared endpoints" ("twice",a ~> a) (check twice)
  expect "partial sharing" ("triple",a ~> a ~> b ~> bool) (check triple)
  expect "single argument" ("weight",a ~> nat) (check weight)
  let libraries = [("Equality",eq),("Transform",transform)]
      code = [(name,m) | (name,Source m _) <- libraries]
  signatures <- mapM (checked . check . snd) libraries
  let libs = zip (map fst libraries) signatures
  decl <- readFile (fixture "Edits") >>= checked . declaration "Ordinary"
  ordinary <- mapping "Ordinary" >>= checked . checkClient ("Edits",decl) libs
  forM_ [("fmap","(a -> b) -> Edit a -> Edit b"),
         ("related","(a -> b -> Bool) -> Edit a -> Edit b -> Bool")] $ \(name,wanted) -> do
    rendered <- display <$> checked (signatureOf (snd ordinary) name)
    unless (rendered == wanted) (fail ("wrong signature " ++ rendered))
    putStrLn (name ++ " : " ++ rendered)
  let dataBody = lowerDecl decl
  base <- checked (bindings (Just ("transform",transform)) dataBody)
  relation <- checked (bindings (Just ("equal",eq)) (Module [] [] []))
  exercise "Ordinary" (Atom "Edit") (("Edits",dataBody):code) ordinary (relation ++ base)

  -- The mapping signature alone allows a constant answer. Demand the
  -- identity law even when both field domains are fully polymorphic.
  constant <- source "Constant" "import Edits\nfmap f x = Keep"
  (bad,ops) <- checked (checkClient ("Edits",decl) [] constant)
  let input = Rigid 0
      output = Rigid 1
      edit = applied "Edit"
  checked $ run $ do
    t <- maybe (reject "missing fmap") id (lookup "fmap" ops)
    unify t ((input ~> output) ~> edit input ~> edit output)
  broken <- checked (foldM define base (modDefs bad))
  failure ["identity failed on Set"] (lawsFor broken [("Set",1)])

  laws <- readStudy "modules/Edits.laws" >>= checked . uncurry parseLaws
  domain <- readStudy "modules/Edits.generated" >>= checked . uncurry parseCover
  let provider name = readStudy ("modules/" ++ name ++ ".surface") >>=
        checked . present (Just ("Equality",eq)) laws domain ["keep","set","replace"]
  (api,direct) <- provider "Direct"
  (other,reversed) <- provider "Reversed"
  unless (api == other) (fail "view interface changed")
  client <- mapping "Client" >>= checked . checkViewClient libs api
  forM_ [("Direct",direct),("Reversed",reversed)] $ \(name,modules) -> do
    let obtain key = maybe (fail ("missing " ++ key)) pure (lookup key modules)
    body <- obtain "@body.Edits"
    views <- obtain "Views"
    scope <- checked (bindings (Just ("equal",eq)) body >>= \vs -> foldM define vs (modDefs views))
    ops <- checked (bindings (Just ("transform",transform)) (Module [] [] []))
    exercise name (Rigid 0) (modules ++ code) client (ops ++ scope)

  -- A probe never authorizes an extra index. Even a hand-supplied family
  -- must pass the independent rigid check, including both component types.
  let require k = checkLibraryWith (\lib -> verifyIndexed lib k >> pure k)
  failure ["both","cannot unify"] (require (a ~> b) twice)
  failure ["both","cannot unify"] (require (a ~> b ~> Index 2 ~> bool) triple)
  -- A provisional check with equal product components could accept
  -- this permutation. The final check must distinguish them.
  swap <- source "Swap" (unlines
    ["swap = derive unit both choice named","unit x = x",
     "both f g (x,y) = (g y, f x)","choice f _ (L x) = L (f x)",
     "choice _ g (R y) = R (g y)","named _ f = f"])
  failure ["both","cannot unify"] (require (a ~> b) swap)
  twiceSig <- checked (check twice)
  misuse <- source "Endomorphism" (unlines
    ["import Edits","import Views","import Twice","positive x = x > 0",
     "bad = twice (structure View) positive"])
  failure ["positive supplies Nat -> Bool"] (checkViewClient [("Twice",twiceSig)] api misuse)
  let (_,env) = client
      edit = Bin "app" (Rigid 0)
      attempt wanted = run $ do
        ty <- maybe (reject "missing fmap") id (lookup "fmap" env)
        unify ty ((nat ~> bool) ~> edit nat ~> wanted)
  failure ["cannot unify"] (attempt (edit nat))
  failure ["cannot unify"] (attempt (Bin "app" (Rigid 1) bool))
  failure ["cannot unify"] (attempt (applied "Other" bool))
