module Study where

import Control.Monad (foldM, forM_, unless)
import Data.List (isInfixOf, isPrefixOf)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import Numeric.Natural (Natural)
import System.Environment (getArgs)
import System.FilePath (takeBaseName)
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)

import Core.Content (termId)
import Core.Cost
import Core.Eval (evalWith)
import Core.Term (termSize)
import Core.Value
import Surface.Compile
import Surface.Interp (interp)
import Surface.Parser (parseTyped)
import Translate (expand)

fixture :: String -> FilePath
fixture name = "experiments/fix-foundation/" ++ name ++ ".surface"

-- Compile a single closed module, optionally rewriting the parsed syntax.
build :: Bool -> FilePath -> IO (Either String Compiled)
build rewrite file = do
  src <- readFile file
  let name = takeBaseName file
  pure $ do
    parsed <- parseTyped file src
    m <- if rewrite then expand parsed else Right parsed
    (loaded,_) <- fromSources (M.singleton name m) name
    compileLoaded loaded

accept :: Bool -> FilePath -> IO Compiled
accept rewrite file = build rewrite file >>= either fail pure

reject :: Bool -> String -> String -> IO ()
reject rewrite name reason = do
  result <- build rewrite (fixture name)
  case result of
    Left err | reason `isInfixOf` err -> putStrLn (name ++ " rejected as expected")
    Left err -> fail err
    Right _ -> fail (name ++ " unexpectedly accepted")

same :: String -> Compiled -> Compiled -> IO ()
same name a b = do
  unless (termId (cStep a) == termId (cStep b)) (fail (name ++ " changed Core"))
  putStrLn (name ++ " identical Core (" ++ show (termSize (cStep a)) ++ " nodes)")

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

run :: Compiled -> Val -> Val -> IO Val
run c s i = do
  let x = boundary s i
      actual = evalWith True (cStep c) x
  unless (interp (cIR c) x == Right actual) (fail "IR and Core disagree")
  pure actual

exercise :: (Val -> Natural) -> Compiled -> IO ()
exercise answer c =
  forM_ [zeroV, N 3, N 7, pairV (N 1) (N 2), listV [N 2,N 1,N 3,N 0]] $ \i ->
    forM_ [zeroV,pairV (N 1) (N 2)] $ \s -> do
      actual <- run c s i
      unless (actual == pairV s (N (answer i))) (fail ("wrong result for " ++ showVal i))

stateful :: IO ()
stateful = do
  let file = "test/cases/ok_tree.surface"
  direct <- accept False file
  translated <- accept True file
  same file direct translated
  let check s (i,answer) = do
        a <- run direct s i
        b <- run translated s i
        unless (a == b && sndV b == answer) (fail "tree round trip failed")
        pure (fstV b)
      pair x y = pairV (N x) (N y)
  _ <- foldM check zeroV [(N 5,pair 1 5),(N 3,pair 2 8),(N 8,pair 3 16),
                          (pair 1 2,zeroV),(N 4,pair 1 4)]
  pure ()

-- Count free variable occurrences under simultaneous let and clause bindings.
scoped :: IO ()
scoped = do
  let answer i = case fromListV i of
        [] -> 1
        xs -> fromIntegral (length [x | x <- xs, asNat x `notElem` [Just 1,Just 2]])
      input = listV (concat (replicate 4 [N 2,N 1,N 3,N 0]))
  forM_ [False,True] $ \rewrite -> do
    c <- accept rewrite (fixture "Scope")
    exercise answer c
    let term = cStep c
        (v,Cost t s) = measure Digits term (boundary zeroV input)
    unless (v == pairV zeroV (N (answer input))) (fail "scope cost run")
    putStrLn (unwords [if rewrite then "translated" else "direct","scope",
                       show (termId term),show (termSize term),show t,show s])

study :: Bool -> IO ()
study early = do
  let number = fromMaybe 0 . asNat
      plus k = (+ k) . number
      total = sum . map number . fromListV
      regular file answer = do
        direct <- accept False file
        translated <- accept True file
        same file direct translated
        mapM_ (exercise answer) [direct,translated]
        pure direct
  stateful
  scoped
  if early then do
    let file = fixture "Scope"
    direct <- accept False file
    accept True file >>= same "scope after early erasure" direct
  else pure ()
  _ <- regular "test/cases/ok_tree_join.surface" (\i -> if spineLen i == 0 then 3 else 5)
  _ <- regular "experiments/fixed-points/DirectTree.surface" total
  _ <- regular (fixture "Poly") (plus 6)
  mutual <- regular (fixture "Mutual") (plus 6)
  otherOrder <- accept False (fixture "Double")
  same "opposite nesting order" mutual otherOrder
  exercise (plus 6) otherOrder
  reject False "Calls" "recursive fields must refer directly"
  accept True (fixture "Calls") >>= exercise total
  accept False (fixture "Pattern") >>= exercise (plus 1)
  higher <- accept False (fixture "Higher")
  reject True "Higher" "expected a trailing ordinary type argument"
  wrapped <- compileFile (fixture "Client") >>= either fail pure
  same "nominal wrapper" higher wrapped
  mapM_ (exercise (plus 2)) [higher,wrapped]
  hidden <- compileFile (fixture "Private")
  case hidden of
    Left err | "unknown or private name Tree" `isInfixOf` err -> putStrLn "Tree constructor hidden"
    Left err -> fail err
    Right _ -> fail "private constructor escaped"
  forM_ [("Kind","expected a unary data constructor"),("Raw","cannot unify Raw with Fix"),
         ("Swap","cannot unify A with B")] $ \(name,reason) ->
    reject False ("reject/" ++ name) reason

visitors :: IO ()
visitors = do
  let number = fromMaybe 0 . asNat
  accept False (fixture "Nested") >>= exercise (sum . map number . fromListV)
  accept False (fixture "Visitor") >>= exercise ((+1) . number)
  forM_ [("Escape","abstract domain escapes"),
         ("Rebuild","cannot unify abstract"),("Recover","with abstract"),
         ("NoProgress","cannot bound the recursion of descendLayer")] $ \(name,reason) ->
    reject False ("reject/" ++ name) reason

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  mode:report:cases <- getArgs
  results <- mapM checkCase cases
  writeFile report (unlines results)
  putStrLn (mode ++ " checked " ++ show (length cases) ++ " existing cases")
  case mode of
    "baseline" -> pure ()
    "primitive" -> study False
    "early" -> study True
    "visitor" -> visitors
    _ -> fail mode

-- Detect changes to existing step IDs or rejection diagnostics.
checkCase :: FilePath -> IO String
checkCase file = do
  src <- readFile file
  let directive = "-- expect-error: "
      errors = [drop (length directive) l | l <- lines src, directive `isPrefixOf` l]
  result <- compileFile file
  case (errors,result) of
    ([],Right c) -> pure (file ++ " " ++ show (termId (cStep c)))
    ([msg],Left e) | msg `isInfixOf` e -> pure (file ++ " " ++ e)
    (_,Left e) -> fail (file ++ ": " ++ e)
    (_,Right _) -> fail (file ++ " unexpectedly accepted")
