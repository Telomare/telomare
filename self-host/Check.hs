-- Independent oracle for the single-file lexer step.
module Main (main, checkLexer, request, boundary) where

import Control.Monad (forM, forM_, unless, when)
import Data.Char (ord)
import Data.List (sort)
import qualified Data.Map as M
import Numeric.Natural (Natural)
import System.Directory (listDirectory)
import System.Environment (getArgs)
import System.FilePath ((</>), takeDirectory, takeExtension)

import qualified Backend.Arena as Arena
import Core.Eval (evalWith)
import Core.Term (termSize)
import Core.Value
import Surface.Compile (Compiled, cIR, cStep, Loaded(..), compileFile, compileLoaded, fromSources, loadTyped)
import Surface.Interp (interp)
import qualified Surface.Lexer as L
import Surface.Parser (parseTyped)
import Surface.Syntax (Pos(..))

number :: Int -> Val
number = N . fromIntegral

text :: String -> Val
text = listV . map (number . ord)

request :: String -> Val
request = pairV (N 1) . text

record :: Int -> Int -> Natural -> Val -> Val
record l c tag payload = pairV (number l) (pairV (number c) (pairV (N tag) payload))

encode :: L.Token -> Val
encode (L.Token (Pos _ l c) t) = case t of
  L.TVar w -> at 0 (text w)
  L.TCon w -> at 1 (text w)
  L.TNat n -> at 2 (listV [N n])
  L.TStr s -> at 3 (text s)
  L.TOp w -> at 4 (text w)
  L.TKw w -> at 5 (text w)
  L.TSym x -> at 6 (text [x])
  L.TVOpen -> at 7 zeroV
  L.TVClose -> at 8 zeroV
  L.TEOF -> at 9 zeroV
  where at = record l c

-- Include a nonzero state and the exact sizes. Even errors reset the state.
boundary :: Val -> Val
boundary input =
  let state = pairV (N 3) (N 2)
  in pairV (pairV (N (nodeCount state)) (N (nodeCount input))) (pairV state input)

check :: String -> Val -> Val -> IO ()
check label expected actual = unless (expected == actual) $
  fail (label ++ " " ++ difference 1 (records expected) (records actual))
  where
    records = fromListV . sndV . sndV
    difference :: Int -> [Val] -> [Val] -> String
    difference n (x:xs) (y:ys) | x == y = difference (n+1) xs ys
    difference n xs ys = "at record " ++ show n ++ ", expected " ++ summary expected xs
                         ++ ", got " ++ summary actual ys
    summary result xs = show (fstV result, fstV (sndV result), take 1 xs)

fixtures :: [String]
fixtures =
  [ "", "  \n\t ", "{- one\ntwo -}--end", "a\r\nb\t\v\f c"
  , "let in if then else case of data import requires ensures decreasing where"
  , "M.N.T M.N.x M.if M._x M.1 M. x.y A.b.C _x' z0 00023 123456789012345678901234567890"
  , "λ Ω.λ Γ.Δ.A αβ' x中٢ \xa0 \x2003 \x3000 \x10400.\x10428"
  , "\"\0\xd7ff\xe000\x10ffff\""
  , "--> --+ ---= -- hi\n---line\na {- {- -} b --"
  , "()[],;{}` \\ +-*/%<>=&|:!.#$^~?@"
  , "\"a\\n\\t\\r\\q\\\"\\\\z\" \"\\\ncontinued\" {- λ -} \"λ😀\""
  , "f = let x = let y = 1 in y\n        z = 2\n    in x\ng = 3"
  , "x = [case a of A -> 1, (let y = case b of B -> 2 in y)]"
  , "x = (case a of\n  A -> let b = 1\n           c = b\n       in c)\ny = 0"
  , "interface Foo a where\n  f :: a\ng = implementation\n  f = 0\nh = 1"
  , "f =\nimplementation\n  g = 1\nh = implementation body\nx = implementation"
  , "let (case a of A -> in x, y)\n  [where x\n , y\n ] of"
  , "x = (let a = 1\n    [case x of Y -> z", "] in , )\n{ let x = 2 }"
  ] ++
  -- The inner 'in' starts before, at or after the binding column.
  [ unlines ["f =", "  let x =", "        let y = z"
            ,replicate (col-1) ' ' ++ "in y", "      w = x", "  in w"]
  | col <- [9,13,15] ]

-- Check the seed's formatted diagnostic as well as the structural reply.
errors :: [(String,Int,Int,Natural,String,String)]
errors =
  [ ("x \n {-",2,2,1,"","unterminated comment")
  , ("x {- a\nb",1,3,1,"","unterminated comment")
  , ("\t\"line\nnext",1,2,2,"","unterminated string")
  , ("\"escape\\",1,1,2,"","unterminated string")
  , ("a\n  '",2,3,0,"'","unexpected character " ++ show '\'')
  , ("λ 😀",1,3,0,"😀","unexpected character " ++ show '😀')
  , ("中",1,1,0,"中","unexpected character " ++ show '中')
  ]

main :: IO ()
main = do
  compiled <- compileFile "self-host/Main.surface" >>= either fail pure
  checkLexer compiled
  checkClients compiled
  args <- getArgs
  when ("--arena" `elem` args) $ probeArena (Arena.prepare (cStep compiled))

checkClients :: Compiled -> IO ()
checkClients lexer = do
  (modules,_) <- loadTyped "self-host/Main.surface" >>= either fail pure
  let client src = either fail pure $ do
        m <- parseTyped "Client.surface" src
        (loaded,_) <- fromSources (M.insert "Client" m (ldSources modules)) "Client"
        c <- compileLoaded loaded
        pure (evalWith True (cStep c) . boundary)
  -- Exercise the parser entry directly, with the same reply encoding.
  typed <- client $ unlines
    [ "import Main", "import Lexer", "import Tokens"
    , "step (_,(_,i)) = (0,case lexSource (map spine (forest i)) of"
    , "  Left (Diagnostic (Pos l col) p) -> failure l col p"
    , "  Right tokens -> (0,map located tokens))" ]
  let run = evalWith True (cStep lexer) . boundary . request
  forM_ (fixtures ++ [src | (src,_,_,_,_,_) <- errors]) $ \src ->
    check ("lexSource " ++ show src) (run src) (typed (text src))

  -- Derive endpoints from the pinned runs, ignoring both levels of
  -- skip widths. This also exercises classes that cannot start a token.
  table <- readFile "self-host/Classes.surface"
  let blocks = read (dropWhile (/= '[') table) :: [(Natural,[(Natural,[Natural])])]
      runs = concatMap snd (concatMap snd blocks)
      starts = scanl (\n r -> n + div r 5) 128 runs
      ends n r = [(n,mod r 5),(n + div r 5 - 1,mod r 5)]
      probes = concat (zipWith ends starts runs) ++ [(last starts,0),(1114111,0)]
      (points,expected) = unzip probes
  classify <- client "import Scanner\nstep (_,(_,i)) = (0,map (compose classify spine) (forest i))\n"
  let result = classify (listV (map N points))
  unless (result == pairV zeroV (listV (map N expected))) (fail "wrong Unicode classification")
  putStrLn ("Checked " ++ show (length probes) ++ " Unicode range endpoints")

-- Reuse the same oracle for experimental front ends.
checkLexer :: Compiled -> IO ()
checkLexer compiled = do
  let run = evalWith True (cStep compiled)
      verify label input reply = do
        let x = boundary input
            expected = pairV zeroV reply
        check (label ++ " Core") expected (run x)
        result <- either fail pure (interp (cIR compiled) x)
        check (label ++ " IR") expected result
      success label src = do
        ts <- either fail pure (L.lexSource label src)
        let expected = pairV zeroV (listV (map encode ts))
        pure (request src,expected,length ts)
  forM_ fixtures $ \src -> do
    (input,reply,_) <- success (show src) src
    verify (show src) input reply
  forM_ errors $ \(src,l,c,k,payload,reason) -> do
    let msg = show (Pos "bad" l c) ++ ": " ++ reason
    case L.lexSource "bad" src of
      Left err | err == msg -> pure ()
      result -> fail ("reference diagnostic changed for " ++ show src ++ " " ++ show result)
    verify (show src) (request src) (pairV (N 2) (listV [record l c k (text payload)]))
  let badOne = pairV (N 1) zeroV
      badLetter = pairV zeroV (pairV (N 1) (N 95))
      shared = N 97
  (_,repeated,_) <- success "shared" "aa"
  verify "shared" (pairV (N 1) (listV [shared,shared])) repeated
  forM_ [zeroV, pairV (N 2) zeroV, pairV badOne zeroV, pairV badOne (text "abc"),
         pairV (N 1) (listV [shared,badLetter,shared]), pairV (N 1) (listV [N 39,badLetter]),
         pairV (N 1) (listV [badOne]), request "\xd800", request "\xdfff",
         pairV (N 1) (listV [N 1114112]), request "'\xd800"] $ \input ->
    verify (show input) input (pairV (N 1) zeroV)
  files <- fmap concat $ forM ["examples","examples/surface","lib","test/cases",
                               "test/bindgen","test/prelude","self-host"] $ \dir -> do
    names <- listDirectory dir
    pure [dir </> name | name <- sort names, takeExtension name == ".surface"]
  counts <- forM files $ \file -> do
    src <- readFile file
    (input,reply,n) <- success file src
    check file (pairV zeroV reply) (run (boundary input))
    when (takeDirectory file == "self-host") $ do
      let edited = src ++ "\n  {-"
          line = 2 + length (filter (== '\n') src)
          expected = pairV (N 2) (listV [record line 3 1 zeroV])
      case L.lexSource file edited of
        Left msg | msg == show (Pos file line 3) ++ ": unterminated comment" ->
          check (file ++ " after edit") (pairV zeroV expected) (run (boundary (request edited)))
        _ -> fail ("expected unterminated comment in edited " ++ file)
    pure n
  putStrLn ("Matched " ++ show (sum counts) ++ " tokens across " ++ show (length files)
            ++ " files. Core tree size " ++ show (termSize (cStep compiled)))

-- Capacity observations are machine-specific. Every completed run must agree.
probeArena :: Arena.Program -> IO ()
probeArena program = do
  let defaults = Arena.defaultLimits
  forM_ [Arena.instructions defaults,7000000] $ \limit -> do
    session <- Arena.open defaults{Arena.instructions = limit} program >>= either (fail . show) pure
    forM_ ["examples/counter.surface","examples/tictactoe.surface","lib/Prelude.surface"] $ \file -> do
      src <- readFile file
      let label = file ++ " at " ++ show limit ++ " instructions"
      result <- Arena.advanceVal session (request src)
      case result of
        Left refusal -> putStrLn (label ++ " hit " ++ show refusal)
        Right (output,step) -> do
          tokens <- either fail pure (L.lexSource file src)
          unless (Arena.statePairs step == 0 && output == pairV zeroV (listV (map encode tokens))) $
            fail (label ++ " disagrees with the seed")
          putStrLn (label ++ " matched")
