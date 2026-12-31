-- Independent oracle for the single-file lexer step.
module Main (main) where

import Control.Monad (forM_, unless, when)
import Numeric.Natural (Natural)
import System.FilePath (takeDirectory)

import Runtime.Image (evaluate)
import Runtime.Value
import Checks (runChecks)
import qualified Checks
import StepChecks (loadClient, loadStep, record, request, sourceFiles, text)
import Telomare (Compiled)
import qualified Surface.Lexer as L
import Surface.Syntax (Pos(..))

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
  where at = record (Pos "" l c)

-- Even errors reset the state.
transition :: Compiled -> Val -> Val
transition compiled = evaluate compiled . boundary (pairV (N 3) (N 2))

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
  compiled <- loadStep "self-host/Main.tel"
  files <- sourceFiles
  runChecks [] $ do
    Checks.check "small inputs" (checkLexer compiled)
    Checks.check "clients and classes" (checkClients compiled)
    forM_ files $ \file -> Checks.check file (checkFile compiled file)

checkClients :: Compiled -> IO ()
checkClients lexer = do
  -- Exercise the parser entry directly, with the same reply encoding.
  typed <- fmap transition $ loadClient
    [ "import Main", "import Lexer", "import Tokens"
    , "step (_,(_,i)) = (0,case lexSource (map spine (forest i)) of"
    , "  Left (Diagnostic (Pos l col) p) -> failure l col p"
    , "  Right tokens -> (0,map located tokens))" ]
  let run = transition lexer . request
  forM_ (fixtures ++ [src | (src,_,_,_,_,_) <- errors]) $ \src ->
    check ("lexSource " ++ show src) (run src) (typed (text src))

  -- Derive endpoints from the pinned runs, ignoring both levels of
  -- skip widths. This also exercises classes that cannot start a token.
  table <- readFile "self-host/Classes.tel"
  let blocks = read (dropWhile (/= '[') table) :: [(Natural,[(Natural,[Natural])])]
      runs = concatMap snd (concatMap snd blocks)
      starts = scanl (\n r -> n + div r 5) 128 runs
      ends n r = [(n,mod r 5),(n + div r 5 - 1,mod r 5)]
      probes = concat (zipWith ends starts runs) ++ [(last starts,0),(1114111,0)]
      (points,expected) = unzip probes
  classify <- transition <$> loadClient ["import Scanner","step (_,(_,i)) = (0,map (compose classify spine) (forest i))"]
  let result = classify (listV (map N points))
  unless (result == pairV zeroV (listV (map N expected))) (fail "wrong Unicode classification")
  putStrLn ("Checked " ++ show (length probes) ++ " Unicode range endpoints")

checkLexer :: Compiled -> IO ()
checkLexer compiled = do
  let run = transition compiled
      verify label input reply = check label (pairV zeroV reply) (run input)
      success label src = do
        ts <- either fail pure (L.lexSource label src)
        let expected = pairV zeroV (listV (map encode ts))
        pure (request src,expected)
  forM_ fixtures $ \src -> do
    (input,reply) <- success (show src) src
    verify (show src) input reply
  forM_ errors $ \(src,l,c,k,payload,reason) -> do
    let msg = show (Pos "bad" l c) ++ ": " ++ reason
    case L.lexSource "bad" src of
      Left err | err == msg -> pure ()
      result -> fail ("reference diagnostic changed for " ++ show src ++ " " ++ show result)
    verify (show src) (request src) (pairV (N 2) (listV [record (Pos "" l c) k (text payload)]))
  let badOne = pairV (N 1) zeroV
      badLetter = pairV zeroV (pairV (N 1) (N 95))
      shared = N 97
  (_,repeated) <- success "shared" "aa"
  verify "shared" (pairV (N 1) (listV [shared,shared])) repeated
  forM_ [zeroV, pairV (N 2) zeroV, pairV badOne zeroV, pairV badOne (text "abc"),
         pairV (N 1) (listV [shared,badLetter,shared]), pairV (N 1) (listV [N 39,badLetter]),
         pairV (N 1) (listV [badOne]), request "\xd800", request "\xdfff",
         pairV (N 1) (listV [N 1114112]), request "'\xd800"] $ \input ->
    verify (show input) input (pairV (N 1) zeroV)

checkFile :: Compiled -> FilePath -> IO ()
checkFile compiled file = do
  src <- readFile file
  tokens <- either fail pure (L.lexSource file src)
  check file (pairV zeroV (pairV zeroV (listV (map encode tokens)))) (transition compiled (request src))
  when (takeDirectory file == "self-host") $ do
    let edited = src ++ "\n  {-"
        line = 2 + length (filter (== '\n') src)
        expected = pairV (N 2) (listV [record (Pos "" line 3) 1 zeroV])
    case L.lexSource file edited of
      Left msg | msg == show (Pos file line 3) ++ ": unterminated comment" ->
        check (file ++ " after edit") (pairV zeroV expected) (transition compiled (request edited))
      _ -> fail ("expected unterminated comment in edited " ++ file)
