-- Run from the repository root. See surface-permissions.md.
import StudyHosts (answersHost)
import Answers (checkPermissions)
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Families (Source(..), load)
import OrderLaw (checkOrder)
import Permissions
import PersistenceHost (readStudy)
import PublicLaw (parseLaws)
import Sealing (provide, link)
import qualified Success
import Surface.Compile
import Surface.Parser (parseModule)
import SyntaxStudy (checked, failure, checkLibrary, studyPrelude)

main :: IO ()
main = do
  let readModule name = readStudy ("answers/" ++ name) >>= checked . uncurry parseModule
      source name = readStudy ("permissions/" ++ name ++ ".surface")
  eq@(Source library _) <- load "experiments/surface/syntax/Equality.surface"
  let lib = ("Equality",eq)
  laws <- readStudy "permissions/Reference.laws" >>= checked . uncurry parseLaws
  original <- source "Original"
  revised <- source "Revised"
  early <- source "Early"
  skip <- source "Skip"
  let ordered cases (file,text) = checkOrder lib file text cases
  reference <- checked (ordered laws original)
  let permissions = publish reference
      allowed = uncurry (accepts permissions lib)
      agrees = uncurry (sameResults reference lib)
  let ab = ["a","b"]
      expected = [[Allow [] ab,Allow [(ab,True)] ["a","c"],Allow [(ab,False)] ["c","b"]],
                  [Allow [] ab,Allow [] ["c","d"]]]
      actual = map snd (snd (requirements permissions))
  unless (actual == expected) (fail ("unexpected permissions " ++ show actual))
  forM_ [original,revised] $ \provider -> do
    checked (allowed provider)
    checked (agrees provider)
  -- Removing a repeated request and reversing independent requests each
  -- violate their original ordered equation, in isolation.
  forM_ laws $ \law -> failure ["ordered law fails"] (ordered [law] revised)
  checked (agrees early)
  failure ["no permission for a c after []"] (allowed early)
  checked (allowed skip)
  failure ["different public answer"] (agrees skip)

  policy <- readModule "Larger.surface"
  contract <- checked (Success.inferBoth policy)
  client <- readModule "Client.surface"
  let verify c = checkPermissions ("Boxes",permissions) ("Policy",c)
  checked (verify contract client)
  failure ["choose a c","precondition of choose"] (verify (Success.forgetAnswer True contract) client)
  failure ["choose c b","precondition of choose"] (verify (Success.forgetAnswer False contract) client)
  let trial body = checked (parseModule "Test" ("import Policy\nimport Boxes\ntrial x y = " ++ body))
  bad <- trial "route choose (box x) (box y) (box 0)"
  failure ["choose a b","precondition of choose"] (verify contract bad)
  strict <- trial "route choose (box 1) (box 1) (box (mod 3 0))"
  failure ["precondition of mod"] (verify contract strict)
  pair <- trial "compareBoth choose (box 1) (box x) (box y) (box 1)"
  checked (verify (Success.forget contract) pair)
  illegal <- trial "compareBoth choose (box 1) (box 2) (box 0) (box 0)"
  failure ["choose c d","precondition of choose"] (verify contract illegal)

  -- Compile the original programs, including both hidden implementations.
  let host = answersHost
  signature <- checked (checkLibrary eq)
  base <- checked studyPrelude
  let compile (file,text) trialModule = do
        impl <- provide [("Equality",signature)] file text
        let modules = link "Boxes" impl ++ [("Equality",library),("Host",host),
                                          ("Policy",policy),("Client",trialModule)]
        compileLoaded (Loaded base (Map.fromList modules) "Host")
  failure ["precondition of choose"] (compile early client)
  forM_ [original,revised] $ \provider ->
    forM_ [(client,(>)),(pair,\x y -> 1 > x && y > 1)] $ \(m,answer) -> do
      compiled <- checked (compile provider m)
      forM_ [(x,y) | x <- [0..8],y <- [0..8]] $ \(x,y) -> do
        let input = pairV (N x) (N y)
            sizes = pairV (N (nodeCount zeroV)) (N (nodeCount input))
            result = Core.evalWith True (cStep compiled) (pairV sizes (pairV zeroV input))
        unless (result == pairV zeroV (if answer x y then N 1 else zeroV))
          (fail ("wrong result on " ++ show (x,y)))
  putStrLn "Permission and value checks passed. Both implementations passed 324 executions in total."
