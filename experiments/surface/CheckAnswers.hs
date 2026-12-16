-- Run from the repository root. See surface-answers.md.
import StudyHosts (answersHost)
import Answers (check)
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families (Source(..), load)
import Sealing (provide, link)
import Surface.Compile
import Surface.Syntax (Module)
import OrderLaw (checkOrder, observations)
import PersistenceHost (readStudy)
import PublicLaw (parseLaws)
import Success
import Surface.Parser (parseModule)
import SyntaxStudy (checked, failure, checkLibrary, studyPrelude)

-- Execute the real implementations, independently of the path proofs.
execute :: [(String,Module)] -> Module -> Module -> (Integer -> Integer -> Bool) -> IO ()
execute modules policy client expected = do
  base <- checked studyPrelude
  let program = ("Policy",policy):("Client",client):modules
  compiled <- checked (compileLoaded (Loaded base (Map.fromList program) "Host"))
  let step = Core.evalWith True (cStep compiled)
  forM_ [(x,y) | x <- [0..8],y <- [0..8]] $ \(x,y) -> do
    let input = pairV (N x) (N y)
        sizes = pairV (N (nodeCount zeroV)) (N (nodeCount input))
        result = step (pairV sizes (pairV zeroV input))
        want = expected (toInteger x) (toInteger y)
    unless (result == pairV zeroV (if want then N 1 else zeroV))
      (fail ("wrong result on " ++ show (x,y)))

main :: IO ()
main = do
  let study name = readStudy ("answers/" ++ name)
      readModule name = study (name ++ ".surface") >>= checked . uncurry parseModule
  larger <- readModule "Larger"
  first <- readModule "First"
  contract <- checked (inferBoth larger)
  putStrLn (describe contract)
  checked (accepts contract first)
  eq@(Source library _) <- load "experiments/surface/syntax/Equality.surface"
  (file,provider) <- study "Boxes.surface"
  laws <- study "Observations.laws" >>= checked . uncurry parseLaws
  boxes <- checked (checkOrder ("Equality",eq) file provider laws)
  unless (map (length . snd) (snd (observations boxes)) == [3,3,4,3,2])
    (fail "unexpected public paths")
  let routeLaw rhs = parseLaws "Route" ("law p a b c . route p (box a) (box b) (box c) = " ++ rhs)
  failure ["expected then"] (routeLaw "if p a b")
  failure ["expected else"] (routeLaw "if p a b then p a c")
  swapped <- checked (routeLaw "if p a b then p c b else p a c")
  failure ["ordered law fails"] (checkOrder ("Equality",eq) file provider swapped)
  client <- readModule "Client"
  let verify c = check ("Boxes",boxes) ("Policy",c)
  checked (verify contract client)
  let trial body = checked (parseModule "Trial" ("import Boxes\nimport Policy\ntrial x y = " ++ body))
      guarded op = trial ("if x + y > 0 then " ++ op ++ " choose (box x) (box y) (box 0) else False")
      denied path = failure [path,"precondition of choose"]
      yes = forgetAnswer False contract
      no = forgetAnswer True contract
      afterTrue = "choose a b = True, choose a c"
      afterFalse = "choose a b = False, choose c b"
  denied afterFalse (verify yes client)
  denied afterTrue (verify no client)
  unguarded <- trial "route choose (box x) (box y) (box 0)"
  denied "[choose a b]" (verify contract unguarded)
  impossible <- trial "route choose (box 0) (box 0) (box 1)"
  denied "[choose a b]" (verify contract impossible)
  strict <- trial "if x + y > 0 then route choose (box x) (box y) (box (mod 1 0)) else False"
  failure ["precondition of mod"] (verify contract strict)
  both <- guarded "both"
  eitherTest <- guarded "eitherTest"
  mixed <- guarded "mixed"
  again <- guarded "again"
  mapM_ (checked . verify contract) [both,eitherTest,mixed,again]
  checked (verify yes both)
  denied afterTrue (verify no both)
  checked (verify no eitherTest)
  denied afterFalse (verify yes eitherTest)
  checked (verify no mixed)
  checked (verify (forget contract) again)
  -- The same path checker must also handle the earlier unary client.
  oldPolicy <- readStudy "success/Factor.surface" >>= checked . uncurry parseModule >>= checked . inferBoth
  oldClient <- readStudy "success/Client.surface" >>= checked . uncurry parseModule
  edits <- readStudy "modules/Edits.laws" >>= checked . uncurry parseLaws
  (direct,source) <- readStudy "modules/Direct.surface"
  oldApi <- checked (checkOrder ("Equality",eq) direct source edits)
  checked (check ("Edits",oldApi) ("Policy",oldPolicy) oldClient)
  failure ["precondition of factor"] (check ("Edits",oldApi) ("Policy",forget oldPolicy) oldClient)

  signature <- checked (checkLibrary eq)
  impl <- checked (provide [("Equality",signature)] file provider)
  let host = answersHost
  let modules = ("Equality",library):("Host",host):link "Boxes" impl
  -- Each omitted implication admits a concrete unsafe replacement.
  base <- checked studyPrelude
  forM_ [(yes,"False"),(no,"True")] $ \(weaker,result) -> do
    constant <- checked (parseModule "Constant" ("choose a b requires a + b > 0\nchoose a b = " ++ result))
    checked (accepts weaker constant)
    failure ["postcondition of @published"] (accepts contract constant)
    let implementations = ("Policy",constant):("Client",client):modules
    failure ["precondition of choose"] (compileLoaded (Loaded base (Map.fromList implementations) "Host"))
  forM_ [(larger,(>)),(first,\x _ -> x > 0)] $ \(policy,answer) -> do
    checked (accepts contract policy)
    forM_ [client,both,eitherTest,mixed,again] $ \caller ->
      execute modules policy caller answer
  putStrLn "Checked both answers and ran 810 input cases."
