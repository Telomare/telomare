-- runghc -isrc -iexperiments/surface experiments/surface/CheckPersistence.hs
import StudyHosts (persistenceHost)
import Control.Monad (forM_, unless)
import Core.Value
import Families (load)
import Persistence
import PublicLaw
import SyntaxStudy

import PersistenceHost

main :: IO ()
main = do
  eq <- load (fixture "Equality")
  laws <- readStudy "modules/Edits.laws" >>= checked . uncurry parseLaws
  domain <- readStudy "modules/Edits.generated" >>= checked . uncurry parseCover
  claims <- readStudy "persistence/Resume.laws" >>= checked . uncurry parseLaws
  unless (length claims == 2) (fail "missing resume law")
  schema <- readStudy "persistence/Saved.surface" >>= checked . uncurry declaration
  let host = persistenceHost
  old <- readStudy "modules/Direct.surface"
  new <- readStudy "modules/Reversed.surface"
  let setup = prepare (Just ("Equality",eq)) laws domain schema
      adapter provider name = readStudy ("persistence/" ++ name ++ ".surface") >>= checked . setup provider
      check a b expected = do
        restored <- checked (reconstruction a b)
        observed <- mapM (\law -> checked (observations law a b)) claims
        let failed = ["replace" | not (null expected)]
        unless (restored == expected && all (== failed) observed) $
          fail ("unexpected discrepancies " ++ show (restored,observed))
        mapM_ putStrLn restored
  direct <- adapter old "Direct"
  reversed <- adapter new "Reversed"
  swapped <- adapter new "Swapped"
  lossy <- adapter new "Lossy"
  forM_ [direct,reversed,swapped] $ \a -> check a a []
  check direct reversed []
  check reversed direct []
  check direct swapped ["replace x1 x2 -> Replaced x1 x2 -> replace x2 x1"]
  check swapped direct ["replace x1 x2 -> Replaced x2 x1 -> replace x2 x1"]
  check lossy lossy ["replace x1 x2 -> Replaced x1 x2 -> replace x1 x1"]
  putStrLn "Symbolic reconstruction and observer checks passed"
  v1 <- compile host direct
  v2 <- compile host reversed
  incompatible <- compile host swapped
  broken <- compile host lossy
  exercise "Direct -> Reversed" id v1 v2
  exercise "Reversed -> Direct" id v2 v1
  exercise "Swapped -> Swapped" id incompatible incompatible
  exercise "Direct -> Swapped" reverse v1 incompatible
  let lose [x,_] = [x,x]
      lose xs = xs
  exercise "Lossy -> Lossy" lose broken broken

  -- Replay a public counterexample. The same incoming replacement
  -- follows the same prior save. Only the reader changes.
  let change = request [N 0,N 1]
      saved = fstV (v1 zeroV change)
      matches reader = not (isZero (sndV (reader saved change)))
  unless (matches v2 && not (matches incompatible) && not (matches broken)) $
    fail "the predicted counterexample did not replay"
  putStrLn "After saving replace 0 1 with Direct, compare to replace 0 1"
  forM_ [("Reversed",v2),("Swapped",incompatible),("Lossy",broken)] $ \(label,reader) ->
    putStrLn ("  " ++ label ++ " gives " ++ show (matches reader))

  -- Probing only against keep cannot detect a field permutation.
  let oneLaw text = do
        parsed <- checked (parseLaws "Probe" text)
        case parsed of
          [law] -> pure law
          _ -> fail "expected one law"
  weak <- oneLaw "law p e y . equalEdit p (restore (save e)) keep = equalEdit p e keep"
  missed <- checked (observations weak direct swapped)
  unless (null missed) (fail "unexpected change to the keep observation")
  forM_ [("law p e y . equalEdit p e y = equalEdit p e y","cannot unify"),
         ("law p e y . equalEdit p (restore (save y)) y = equalEdit p e y","cannot unify"),
         ("law p e y . equalEdit p (restore (save e)) Idle = equalEdit p e y","unknown name Idle")] $
    \(text,reason) -> do
      law <- oneLaw text
      failure [reason] (observations law direct reversed)

  reordered <- checked (declaration "Format" "data Saved a = Unchanged | Replaced a a | Assigned a")
  source <- readStudy "persistence/Reversed.surface"
  other <- checked (prepare (Just ("Equality",eq)) laws domain reordered new source)
  failure ["different saved schemas"] (reconstruction direct other)

  -- No library, field predicate or equality is available. The setter
  -- stores a duplicate and the wire carries only the second copy.
  let copies = ("Copies","export (Copy, copy)\ndata Copy a = Both a a\ncopy x = Both x x")
  generated <- checked (parseCover "Copies" "generated Copy = copy")
  box <- checked (declaration "Box" "data Box a = Entry a")
  let small text = prepare Nothing [] generated box copies ("Adapter",text)
  copy <- checked (small "save (Both _ y) = Entry y\nrestore (Entry x) = copy x")
  result <- checked (reconstruction copy copy)
  unless (null result) (fail "lost the copied value")
  putStrLn "Copy reconstructed without an observation library"
  let save = "save (Both x _) = Entry x\n"
      restore = "restore (Entry x) = copy x\n"
  forM_ [(save ++ save ++ restore,"exactly one equation"),
         (save ++ "restore (Entry x) = Both x x","invalid restore result"),
         ("save (Both x x) = Entry x\n" ++ restore,"repeated pattern variable"),
         ("save (Both 0 x) = Entry x\n" ++ restore,"cannot inspect a field"),
         ("save (Both _ _) = Entry 0\n" ++ restore,"invalid save result")] $
    \(text,reason) -> failure [reason] (small text)
