-- runghc -isrc -iexperiments/surface experiments/surface/CheckLaws.hs
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families (Source(..), load, source)
import PublicLaw
import Sealing
import Surface.Compile
import Surface.Syntax
import SyntaxStudy

path :: String -> FilePath
path name = "experiments/surface/modules/" ++ name

-- Cross-check every refutation with ordinary specialization and execution.
verify :: (String,Source) -> (Public,Module) -> Witness -> IO ()
verify (name,Source library _) provider witness = do
  let (m,(actual,promised)) = replay "Edits" witness
      modules = link "Edits" provider ++ [(name,library),("Witness",m)]
  pre <- checked studyPrelude
  compiled <- checked (compileLoaded (Loaded pre (Map.fromList modules) "Witness"))
  let bit b = if b then N 1 else zeroV
      result = sndV (Core.evalWith True (cStep compiled) (pairV (N 1) (N 1)))
  unless (actual /= promised && result == pairV (bit actual) (bit promised)) $
    fail ("counterexample did not reproduce " ++ showVal result)
  putStr (diagnostic witness)

report :: (String,Source) -> String -> String -> [Law] -> Int -> IO [String]
report library label input laws expected = do
  (provider,witnesses) <- checked (checkProvider library label input laws)
  let count = length witnesses
  putStrLn (label ++ " proved " ++ show (length laws-count) ++ " of " ++ show (length laws))
  unless (count == expected) (fail "unexpected law result")
  mapM_ (verify library provider) witnesses
  pure (map diagnostic witnesses)

main :: IO ()
main = do
  eq <- load (fixture "Equality")
  let library = ("Equality",eq)
      file = path "Edits.laws"
      readProvider name = readFile (path (name ++ ".surface"))
      parse = checked . parseLaws "Test"
  laws <- readFile file >>= checked . parseLaws file
  unless (length laws == 9) (fail "expected all nine public equations")
  direct <- readProvider "Direct"
  reversed <- readProvider "Reversed"
  merged <- readProvider "Merged"
  _ <- report library "Direct" direct laws 0
  _ <- report library "Reversed" reversed laws 0
  messages <- report library "Merged" merged laws 2
  let expected line term = unlines [file ++ ":" ++ line ++ ":1  law fails",
        "  equalEdit (==) " ++ term ++ " gives True", "  expected False"]
  unless (messages == [expected "7" "(set 0) (replace 0 0)",
                       expected "10" "(replace 0 0) (set 0)"]) $
    fail "unexpected public diagnostic"

  -- A type-correct change to the imported library reverses one
  -- comparison. A symmetric test callback would miss this error.
  flipped <- source "Flipped" $ unlines
    ["equal = derive unit both choice named",
     "unit _ _ = True",
     "both f g (x,y) (u,v) = f u x && g y v",
     "choice f _ (L x) (L y) = f x y",
     "choice _ g (R x) (R y) = g x y",
     "choice _ _ _ _ = False",
     "named _ f = f"]
  flippedMessages <- report ("Equality",flipped) "Flipped" direct laws 1
  unless (flippedMessages == [unlines [file ++ ":11:1  law fails",
    "  equalEdit (>) (replace 0 1) (replace 1 0) gives True",
    "  expected False from 0 > 1 && 1 > 0"]]) (fail "unexpected asymmetric witness")

  -- Neither equality nor (>) distinguishes these two diagonal calls.
  diagonal <- parse "law p a b . equalEdit p (set a) (set a) = p b b"
  _ <- report library "Diagonal" direct diagonal 1

  -- The same reasoning works for an independently written unary predicate.
  every <- load (fixture "Every")
  let predicates = unlines ["export (Box, empty, box, allBox)", "import Every",
                            "data Box t = Empty | Full t", "empty = Empty",
                            "box = Full", "allBox = every (structure Box)"]
  unary <- parse (unlines ["law q . allBox q empty = True",
                          "law q x . allBox q (box x) = q x",
                          "law q x . allBox q (box x) = False"])
  _ <- report ("Every",every) "Box" predicates unary 1

  -- Invalid laws fail before any observation of the implementation.
  forM_ [("law p . equalEdit p Keep keep = True","unknown name Keep"),
         ("law p a . equalEdit p (set a) (set a) = a","cannot unify"),
         ("law p set . equalEdit p keep keep = True","shadows an export"),
         ("law p a . equalEdit p (set a) keep = p a","cannot unify")] $ \(s,msg) -> do
    test <- parse s
    failure [msg] (checkProvider library "Direct" direct test)
  failure ["duplicate law parameter"] (parseLaws "Test" "law p a a . p a a = True")
  failure ["unexpected token"] (parseLaws "Test" "law p a . p a a = True = False")
  -- A type-correct disjunction cannot be approximated as a conjunction.
  disj <- source "Disjunction" $ unlines
    ["every = derive unit both choice named",
     "unit _ = True",
     "both f g (x,y) = f x || g y",
     "choice f _ (L x) = f x",
     "choice _ g (R y) = g y",
     "named _ f = f"]
  let two = unlines ["export (Box, box, allBox)", "import Every",
                     "data Box t = Full t t", "box x = Full x x",
                     "allBox = every (structure Box)"]
  repeated <- parse "law q x . allBox q (box x) = q x"
  failure ["outside the conjunction fragment"] (checkProvider ("Every",disj) "Two" two repeated)
