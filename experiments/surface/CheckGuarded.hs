-- Run from the repository root. See surface-guarded.md.
import StudyHosts (guardedHost)
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families (Source(..), load)
import Guarded (checkClient)
import OrderLaw (checkOrder)
import PersistenceHost (readStudy)
import PublicLaw (parseLaws, publish)
import Sealing (provide,link)
import Surface.Compile
import Surface.Parser (parseModule)
import Surface.Syntax (Module(..))
import SyntaxStudy (checked, failure, checkLibrary, studyPrelude)

-- Independently compile the original caller, including the private
-- provider and the library, using the existing compiler.
original :: Source -> String -> Module -> Module -> Either String Compiled
original lib@(Source body _) provider host client = do
  prelude <- studyPrelude
  signature <- checkLibrary lib
  impl <- provide [("Equality",signature)] "Edits" provider
  let modules = link "Edits" impl ++ [("Equality",body),("Host",host),("Client",client)]
  compileLoaded (Loaded prelude (Map.fromList modules) "Host")

main :: IO ()
main = do
  let study file = load ("experiments/surface/" ++ file ++ ".surface")
      readProvider name = snd <$> readStudy ("modules/" ++ name ++ ".surface")
      readLaws file = readStudy file >>= checked . uncurry parseLaws
  eq <- study "syntax/Equality"
  backwards <- study "use/RightFirst"
  direct <- readProvider "Direct"
  permuted <- readProvider "Permuted"
  laws <- readLaws "modules/Edits.laws"
  reverseLaw <- readLaws "guarded/Reverse.laws"
  let host = guardedHost
  (file,source) <- readStudy "guarded/Factor.surface"
  example <- checked (parseModule file source)
  let ordered lib provider = checkOrder ("Equality",lib) "Edits" provider
      check api = checkClient ("Edits",api) host
      client args = do
        trial <- checked (parseModule "Trial" ("trial x = equalEdit factor " ++ args))
        pure example {modDefs = take 1 (modDefs example) ++ modDefs trial}
      denied = failure ["precondition of factor"]
  forward <- checked (ordered eq direct laws)
  backward <- checked (ordered backwards direct reverseLaw)
  checked (check forward example)
  denied (check backward example)
  denied (original backwards direct host example)
  _ <- checked (publish ("Equality",backwards) "Edits" direct laws Nothing)
  failure ["ordered law fails"] (ordered backwards direct laws)
  forM_ [(eq,direct),(backwards,permuted)] $ \(lib,provider) -> do
    api <- checked (ordered lib provider laws)
    checked (check api example)
    compiled <- checked (original lib provider host example)
    let step = Core.evalWith True (cStep compiled)
        inputs = [(N x, x > 0 && 12 `mod` x == 0) | x <- [0..32]]
              ++ [(pairV (N 2) zeroV,False)]
    forM_ inputs $ \(input,want) -> do
      let s = N 1
          sizes = pairV (N (nodeCount s)) (N (nodeCount input))
          result = step (pairV sizes (pairV s input))
      unless (result == pairV s (if want then N 1 else zeroV))
        (fail ("wrong result for " ++ showVal input))
  forM_ ["(replace 0 12) (replace 1 0)", "(set 3) keep",
         "(replace x 12) (replace 1 2)"] $ \args -> do
    m <- client args
    checked (check forward m)
    _ <- checked (original eq direct host m)
    pure ()
  forM_ ["(replace 1 12) (replace 1 0)", "(replace x 12) (replace 1 0)",
         "(replace 0 12) (replace 0 1)", "(set 0) (set 0)"] $ \args -> do
    m <- client args
    denied (check forward m)
    denied (original eq direct host m)
  forM_ ["(replace 0 (mod 12 0)) (replace 1 0)",
         "(replace x (mod 12 x)) (replace 1 1)", "(set (mod 5 0)) keep"] $ \args -> do
    strict <- client args
    failure ["precondition of mod"] (check forward strict)
    failure ["precondition of mod"] (original eq direct host strict)
  missing <- checked (ordered eq direct (init laws))
  failure ["no matching ordered equation"] (check missing example)
  -- Never lose the typing obligations of a predicate that is skipped.
  wrong <- checked (parseModule "Wrong" (unlines
    ["import Edits","one x = x > 0","trial x = equalEdit one keep keep"]))
  failure ["fully applied predicate"] (check forward wrong)
  failure ["unexpected client"] (checkClient ("Other",forward) host example)

  -- A unary predicate and a separate public module use the same rule.
  every <- study "syntax/Every"
  let box = unlines ["export (Box, box, allBox)", "import Every",
                     "data Box a = Full a a", "box = Full",
                     "allBox = every (structure Box)"]
      small arg = checked (parseModule "Small" (unlines
        ["import Boxes","small d requires d > 0","small d = d < 3",
         "trial x = allBox small (box " ++ arg ++ " 0)"]))
  unary <- checked (parseLaws "Box" "law q a b . allBox q (box a b) = q a && q b")
  boxes <- checked (checkOrder ("Every",every) "Box" box unary)
  let checkBox = checkClient ("Boxes",boxes) host
  small "(x + 3)" >>= checked . checkBox
  small "(x + 1)" >>= failure ["precondition of small"] . checkBox
  putStrLn "Checked guarded callbacks and ran the original program on two private layouts."
