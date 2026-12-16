-- Run from the repository root. See surface-order.md.
import Control.Monad (forM_, unless)
import Families (load)
import OrderLaw
import PersistenceHost (readStudy)
import PublicLaw (parseLaws, publish)
import SyntaxStudy (checked, failure)

-- Clients see only paths over the public parameters. A condition that
-- mentions an unasked question imposes no restriction on that path.
charges :: [([String],Bool)] -> ([String] -> Int) -> [Path] -> [Int]
charges known price paths =
  [sum (map (price . fst) calls) | Path calls _ <- paths,
    all (\(q,b) -> maybe True (== b) (lookup q known)) calls]

main :: IO ()
main = do
  let study file = load ("experiments/surface/" ++ file ++ ".surface")
      readProvider name = snd <$> readStudy (name ++ ".surface")
      parse = checked . parseLaws "Test"
      paths = map snd . snd . observations
  eq <- study "syntax/Equality"
  backwards <- study "use/RightFirst"
  repeated <- study "fusion/Repeat"
  explicit <- study "order/Explicit"
  strict <- study "order/Strict"
  sharedResult <- study "use/Shared"
  wrongResult <- study "use/Branches"
  biased <- study "induction/Biased"
  [comparison,visit] <- readStudy "order/Traversal.laws" >>= checked . uncurry parseLaws
  let compareWithModel lib = checkTraversal lib explicit comparison
  checked (compareWithModel eq)
  checked (checkTraversal sharedResult explicit visit)
  failure ["both L=False R=False","[\"R\"]","[\"L\"]"] (compareWithModel backwards)
  failure ["both L=False R=False","[\"L\",\"R\"]"] (compareWithModel strict)
  failure ["both L=True R=False","[\"L\",\"L\",\"R\"]"] (compareWithModel repeated)
  failure ["choice LR","returns True","returns False"] (compareWithModel biased)
  failure ["both L=False R=False"] (checkTraversal wrongResult explicit visit)
  swapped <- parse "law p x y . equal p x y = fromLeft p y x"
  failure ["corresponding predicate applications"] (checkTraversal eq explicit (head swapped))
  direct <- readProvider "modules/Direct"
  other <- readProvider "order/Other"
  permuted <- readProvider "modules/Permuted"
  reversed <- readProvider "modules/Reversed"
  laws <- readStudy "modules/Edits.laws" >>= checked . uncurry parseLaws
  let certify lib provider = checkOrder ("Equality",lib) "Edit" provider laws
      sameValues lib provider = checked (publish ("Equality",lib) "Edit" provider laws Nothing)
      first = ["a","c"]
      second = ["b","d"]
      left b = (first,b)
      right b = (second,b)
      expected = [Path [left False] False,Path [left True,right False] False,
                  Path [left True,right True] True]
  -- Both field layouts and both traversal orders agree on answers.
  forM_ [direct,permuted] $ \provider ->
    forM_ [eq,backwards] $ \lib -> do
      _ <- sameValues lib provider
      pure ()
  verified <- checked (certify eq direct)
  let public = fst (observations verified)
      proof = paths verified
      replace = last proof
  unless (map length proof == [1,1,1,1,2,1,1,1,3] && replace == expected)
    (fail "unexpected public observations")
  forM_ [(eq,other),(backwards,permuted)] $ \(lib,provider) -> do
    actual <- checked (certify lib provider)
    unless (fst (observations actual) == public && paths actual == proof)
      (fail "provider changed its public promise")
  let price q = if q == first then 3 else 100
  unless (charges [left False] price replace == [3] &&
          charges [left True] price replace == [103,103] &&
          charges [right False] price replace == [3,103])
    (fail "incorrect conditional charges")
  -- Ordinary equations pass on all of these. Observe the same source
  -- again, retaining calls even when the answer is already known.
  forM_ [(backwards,direct),(eq,permuted)] $ \(lib,provider) ->
    failure ["observed [p b d = False]","expected [p a c = False]"] (certify lib provider)
  forM_ [(eq,reversed),(repeated,direct)] $ \(lib,provider) -> do
    _ <- sameValues lib provider
    failure ["[p a c = True] [p a c = True]"] (certify lib provider)
  failure ["[p a c = False] [p b d = False]"] (certify strict direct)
  failure ["[p a c = True] [p a c = True]"] (certify backwards reversed)
  -- An interface can promise the order of just one public case.
  single <- checked (checkOrder ("Equality",eq) "Edit" permuted [laws !! 4])
  unless (map length (paths single) == [2]) (fail "unexpected extra promises")
  hidden <- parse "law p a c . equalEdit p (Set a) (set c) = p a c"
  failure ["unknown name Set"] (checkOrder ("Equality",eq) "Edit" direct hidden)

  every <- study "syntax/Every"
  let box = unlines ["export (Box, box, allBox)", "import Every",
                     "data Box t = Full t t", "box x = Full x x",
                     "allBox = every (structure Box)"]
      unary = checkOrder ("Every",every) "Box" box
  shared <- parse "law q x . allBox q (box x) = q x && q x"
  checkedRepeated <- checked (unary shared)
  let ask b = (["x"],b)
  unless (paths checkedRepeated == [[Path [ask False] False,Path [ask True,ask True] True]])
    (fail "repeated questions must receive the same answer")
  fewer <- parse "law q x . allBox q (box x) = q x"
  failure ["[q x = True] [q x = True]"] (unary fewer)
  bad <- parse "law q x . allBox q (box x) = False"
  failure ["ordered law fails","expected returns False"] (unary bad)
  -- A chain of k tests has k+1 paths, regardless of how many predicates
  -- would differ only on unasked arguments.
  let fields = ["x" ++ show i | i <- [1..16::Int]]
      xs = unwords fields
      batch = unlines ["export (Batch, batch, allBatch)", "import Every",
                       "data Batch a = Pack " ++ unwords (map (const "a") fields),
                       "batch = Pack", "allBatch = every (structure Batch)"]
      condition = foldr1 (\x y -> x ++ " && " ++ y) (map ("q " ++) fields)
  chain <- parse ("law q " ++ xs ++ " . allBatch q (batch " ++ xs ++ ") = " ++ condition)
  batchProof <- checked (checkOrder ("Every",every) "Batch" batch chain)
  let prefixes = [Path (zip (map (:[]) fields) (replicate i True ++ [False])) False
                 | i <- [0..15]] ++ [Path [([x],True) | x <- fields] True]
  unless (paths batchProof == [prefixes]) (fail "unexpected prefix order")
  putStrLn "Ordered structural and public equations passed, including all 17 batch paths."
