-- Run from the repository root. See surface-field-use.md.
import CallTrace
import Control.Monad.State.Strict (lift)
import Families (Source,load)
import Induction (Proof, Target(..), instantiate, prove)
import PublicLaw (parseLaws)
import PersistenceHost (readStudy)
import Surface.Syntax (modDefs)
import FieldUse
import SyntaxStudy (Decl, checked, failure, fixture, declaration)
import Control.Monad (forM_,unless)

-- Execute the two instantiated definitions with observable field policies.
-- This is a cross-check of the induction argument on concrete declarations.
program :: Decl -> Source -> Source -> Proof -> IO Env
program decl mapper relation proof = do
  modules <- checked (instantiate proof (Ordinary decl))
  let body name = maybe (fail ("missing " ++ name)) (pure . modDefs) (lookup name modules)
  constructors <- body "Edits"
  laws <- body "Laws"
  (env,calls) <- checked $ runTrace $ do
    t <- library mapper "transform"
    r <- library relation "equal"
    definitions (t ++ r ++ base) (constructors ++ laws)
  unless (null calls) (fail "unexpected calls at definition time")
  pure env

audit :: Env -> (String,String) -> (String,String) -> String -> Bool -> String -> String -> IO ()
audit env left right fails answer eager fused = do
  let construct (name,fields) = invoke env name [Mark [i] | i <- fields]
      transform role = Function $ \v -> case v of
        Mark [i] -> record [role,i] >> pure (Mark [role,i])
        _ -> lift (Left "expected a field")
      predicate = Function $ \x -> pure $ Function $ \y -> case (x,y) of
        (Mark ['f',i],Mark ['g',j]) | i == j ->
          record ['p',i] >> pure (Bit (notElem i fails))
        _ -> lift (Left "misaligned predicate arguments")
  forM_ [("law1Left",eager),("law1Right",fused)] $ \(side,want) -> do
    (result,calls) <- checked $ runTrace $ do
      x <- construct left
      y <- construct right
      invoke env side [predicate,transform 'f',transform 'g',x,y]
    unless (same result (Bit answer) && calls == words want) $
      fail (show (side,left,right,answer,want,calls))

main :: IO ()
main = do
  let study file = load ("experiments/surface/" ++ file ++ ".surface")
  forM_ [("views/Transform",ExactlyOnce),("syntax/Equality",AtMostOnce),
         ("syntax/Every",AtMostOnce),("induction/FirstOnly",AtMostOnce),
         ("induction/Biased",AtMostOnce),("use/Shared",AtMostOnce),
         ("use/Branches",ExactlyOnce),("use/RightFirst",AtMostOnce)] $ \(file,want) -> do
    src <- study file
    got <- checked (usage src)
    unless (got == want) (fail file)
    putStrLn (file ++ "  " ++ show got)
  forM_ ["use/Alias","fusion/Repeat"] $ \file ->
    study file >>= failure ["both","calls L twice"] . usage
  study "use/OnePath" >>= failure ["both L=False R=True","calls R twice"] . usage
  study "use/RepeatNamed" >>= failure ["named N=True","calls N twice"] . usage
  study "use/Discard" >>= failure ["both","calls L twice"] . usage
  study "functor/Incomplete" >>= failure ["choice R","uncovered"] . usage
  helpers <- study "induction/Helpers"
  checked (forwarding helpers "through")
  extra <- study "use/RepeatHelper"
  failure ["failed forwarding"] (forwarding extra "through")

  mapper <- study "views/Transform"
  relation <- study "syntax/Equality"
  repeated <- study "fusion/Repeat"
  reverseOrder <- study "use/RightFirst"
  law:other:_ <- readStudy "induction/Relations.laws" >>= checked . uncurry parseLaws
  decl <- readFile (fixture "Edits") >>= checked . declaration "Edits"
  let certify r h = comparisonFusion mapper r h "through"
      accepted r = checked (certify r helpers law) >>= program decl mapper r
      rejected r h reason = do
        -- The value equation alone succeeds in both negative examples.
        proof <- checked (prove [("Transform",mapper),("Equality",r)] h [law])
        failure [reason] (certify r h law)
        program decl mapper r proof
      pair = ("Replace","12")
      allMaps = "f1 f2 g1 g2 "
  failure ["expected the eager-to-fused"] (certify relation helpers other)
  ordinary <- accepted relation
  audit ordinary ("Keep","") ("Keep","") "" True "" ""
  audit ordinary ("Set","1") pair "" False "f1 g1 g2" ""
  audit ordinary pair pair "1" False (allMaps ++ "p1") "f1 g1 p1"
  audit ordinary pair pair "" True (allMaps ++ "p1 p2") "f1 g1 p1 f2 g2 p2"
  audit ordinary ("Replace","11") ("Replace","11") "" True
    "f1 f1 g1 g1 p1 p1" "f1 g1 p1 f1 g1 p1"
  backwards <- accepted reverseOrder
  audit backwards pair pair "1" False (allMaps ++ "p2 p1") "f2 g2 p2 f1 g1 p1"
  twice <- rejected repeated helpers "calls L twice"
  audit twice pair pair "" True (allMaps ++ "p1 p1 p2") "f1 g1 p1 f1 g1 p1 f2 g2 p2"
  waste <- rejected relation extra "failed forwarding"
  audit waste ("Set","1") ("Set","1") "1" False "f1 g1 p1" "f1 g1 p1 f1"
  batch <- checked (declaration "Batch" "data Batch a = Pack a a a a a")
  long <- checked (certify relation helpers law) >>= program batch mapper relation
  audit long ("Pack","12345") ("Pack","12345") "3" False
    "f1 f2 f3 f4 f5 g1 g2 g3 g4 g5 p1 p2 p3" "f1 g1 p1 f2 g2 p2 f3 g3 p3"
  putStrLn "Checked field use, comparison fusion and nine pairs of traces."
