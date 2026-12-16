-- runghc -isrc -iexperiments/surface experiments/surface/CheckSyntax.hs
-- A syntax experiment. Everything after the static bindings goes through
-- the existing specializer, proof checker and core evaluator.
import Control.Monad (forM, forM_, unless)
import SyntaxStudy
import qualified Data.Map as Map
import qualified Core.Eval as Core
import Core.Value
import Families
import Surface.Compile
import Surface.Syntax
import Unify


-- The old step protocol supplies four natural numbers. Exercise all
-- nine combinations of constructor tags without relying on their encoding.
step :: Def
step = Def "step" noPos [Clause noPos [patternIn] (EPair (var "state") results), fallback] Nothing Nothing
  where
    fallback = Clause noPos [PWild] (EPair (ENat 0) (ENat 0))
    parameter = PVar noPos
    pair x y = PPair (parameter x) (parameter y)
    patternIn = PPair PWild (PPair (parameter "state") (PPair (pair "x" "y") (pair "u" "v")))
    edits x y = [var "Keep",call "Set" [var x],call "Replace" [var x,var y]]
    left = edits "x" "y"
    right = edits "u" "v"
    tests = [call op [a,b] | op <- ["exact","byParity"], a <- left, b <- right]
         ++ [call "valid" [a] | a <- left]
    results = EPair (var "example") (EPair (var "divisors") (foldr EPair (ENat 0) tests))

execute :: Module -> [(String,Source)] -> Decl -> Module -> IO ()
execute pre libs decl client = do
  let modules = [("Edits",lowerDecl decl),("Client",client {modDefs = modDefs client ++ [step]})]
                ++ [(name,m) | (name,Source m _) <- libs]
  compiled <- checked (compileLoaded (Loaded pre (Map.fromList modules) "Client"))
  let evaluate = Core.evalWith True (cStep compiled)
      edits x y = [[],[x],[x,y]]
      boolean True = N 1
      boolean False = N 0
      values = [0..3]
      samples = [(x,y,u,v) | x <- values, y <- values, u <- values, v <- values]
  forM_ samples $ \sample@(x,y,u,v) -> do
    let input = pairV (pairV (N x) (N y)) (pairV (N u) (N v))
        args = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
        got = sndV (evaluate args)
        tests = [map f a == map f b | f <- [id,flip mod 2], a <- edits x y, b <- edits u v]
             ++ [all (>0) a | a <- edits x y]
        want = pairV (pairV zeroV (N 1)) (pairV (pairV (N 1) (N 1)) (listV (map boolean tests)))
    unless (got == want) $ fail (show sample ++ " got " ++ showVal got ++ " expected " ++ showVal want)
  putStrLn ("Passed " ++ show (length samples) ++ " inputs for " ++ show decl)


main :: IO ()
main = do
  let path = fixture "Edits"
  decl <- readFile path >>= checked . declaration path
  let names = ["Equality","Every"]
  libs <- mapM (load . fixture) names
  signatures <- mapM (checked . checkLibrary) libs
  let check d = checkClient ("Edits",d) (zip names signatures)
      client = check decl
  unless (signatures == [("equal",index ~> index ~> bool),("every",index ~> bool)]) $
    fail "unexpected operation families"
  forM_ signatures $ \(name,k) -> putStrLn (name ++ " uses " ++ display k)
  good <- load (fixture "Client")
  (m,env) <- checked (client good)
  interfaces <- forM (reverse (take (length (modDefs m)) env)) $ \(name,infer) -> do
    t <- checked (run infer)
    putStrLn (name ++ " : " ++ display t)
    pure (name,t)
  let edit = applied "Edit"
      cmp t = t ~> t ~> bool
      expected = [("equalEdit",cmp (U 0) ~> cmp (edit (U 0))),
                  ("exact",cmp (edit nat)),("byParity",cmp (edit nat)),
                  ("valid",edit nat ~> bool),("allDivide",edit positive ~> bool)]
  forM_ expected $ \(name,t) -> unless (lookup name interfaces == Just t) $
    fail ("wrong interface for " ++ name)

  bad <- load (fixture "Bad")
  failure ["equalEdit expects a -> a -> Bool","positive supplies Nat -> Bool"] (client bad)
  badField <- load (fixture "BadField")
  failure ["allDivide expects Edit Positive","Replace argument 2 expects Positive",
           "0 is not positive"] (client badField)
  hidden <- source "Hidden" "import Equality\nbad = equal (structure Edit)"
  failure ["no visible structure for Edit"] (client hidden)
  private <- source "Private" "import Equality\nbad = unit"
  failure ["unknown name unit"] (client private)
  failure ["duplicate constructor"] (declaration path "data Edit a = Set a | Set a a")

  pre <- checked studyPrelude
  execute pre (zip names libs) decl m
  reordered <- checked (declaration path "data Edit x = Replace x x | Keep | Set x")
  (m',_) <- checked (check reordered good)
  execute pre (zip names libs) reordered m'
