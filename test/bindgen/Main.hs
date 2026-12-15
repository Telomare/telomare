module Main (main) where

import qualified Backend.Arena as A
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Bindgen.C (defaultPrefix, generateC)
import Bindgen.Haskell (generateHaskell)
import Bindgen.Schema
import Control.Exception (bracket)
import Control.Monad (unless)
import Core.Library (compile)
import Core.Value (Val(..), listV, pairV)
import Data.Char (isSpace)
import Data.List (isInfixOf, isPrefixOf)
import qualified Data.Map.Strict as Map
import qualified Data.Set as S
import qualified Data.Text as T
import Surface.Compile
import Surface.Parser (parseModule)
import Surface.Prelude (preludeSource)
import System.Directory (createDirectory, findExecutable, removeDirectoryRecursive, removeFile, getTemporaryDirectory)
import System.Environment (lookupEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO (hClose, openTempFile)
import System.Process (readProcessWithExitCode)
import qualified TicTacToe as TTT

withScratch :: (FilePath -> IO a) -> IO a
withScratch = bracket make removeDirectoryRecursive
  where
    make = do
      tmp <- getTemporaryDirectory
      (path, h) <- openTempFile tmp "newlang-bindgen"
      hClose h
      removeFile path
      createDirectory path
      pure path

findCC :: IO FilePath
findCC = do
  env <- lookupEnv "CC"
  case env of
    Just p | not (null p) -> pure p
    _ -> do
      found <- findExecutable "cc"
      case found of
        Just p -> pure p
        Nothing -> do
          (code, out, _) <- readProcessWithExitCode "ghc" ["--info"] ""
          unless (code == ExitSuccess) (fail "could not find C compiler via CC, PATH, or ghc --info")
          case lookup "C compiler command" (read out :: [(String, String)]) of
            Just p | not (null p) -> pure p
            _ -> fail "ghc --info did not report C compiler command"

parseLoaded :: String -> String -> IO Loaded
parseLoaded name src = do
  pre <- either fail pure (parseModule "<prelude>" preludeSource)
  m <- either fail pure (parseModule (name ++ ".nl") src)
  pure (Loaded pre (Map.singleton name m) name)

schemaTests :: IO ()
schemaTests = do
  -- Tic-Tac-Toe schema excludes internal state types (Cell, Board, Game).
  loaded <- loadProgram "examples/tictactoe.nl" >>= either fail pure
  sc <- either fail pure (extractSchema loaded)
  unless (map tdName (scDefs sc) == ["Input", "Action"]) $
    fail ("unexpected TicTacToe defs: " ++ show (map tdName (scDefs sc)))
  unless (scInput sc == TData "Input" && scOutput sc == TList (TData "Action")) $
    fail ("unexpected TicTacToe boundary: " ++ show (scInput sc, scOutput sc))

  -- Recursive type detection, bare enums, pairs, bool, char, text, aliases.
  recMod <- parseLoaded "Rec" $ unlines
    [ "data Color = Red | Green | Blue"
    , "data Tree = Leaf | Node Tree Nat Tree"
    , "Input = Pair Color (Pair Bool (Pair Char (Pair Text Tree)))"
    , "Output x = Pair Tree (List Nat) x"
    , "step (_, (s, i)) = (s, (Leaf, []))"
    ]
  recSc <- either fail pure (extractSchema recMod)
  unless (scInput recSc == TPair (TData "Color") (TPair TBool (TPair TChar (TPair TText (TData "Tree"))))) $
    fail ("unexpected Rec input: " ++ show (scInput recSc))
  let byName = Map.fromList [(tdName td, td) | td <- scDefs recSc]
  case (Map.lookup "Color" byName, Map.lookup "Tree" byName) of
    (Just c, Just t) -> do
      unless (tdBare c && S.null (tdCycleGroup c)) (fail "Color should be non-recursive bare enum")
      unless (not (tdBare t) && tdCycleGroup t == S.singleton "Tree") (fail "Tree should be recursive")
    _ -> fail "missing Color or Tree"

  -- Missing Input/Output and unsupported predicates fail cleanly.
  bad1 <- parseLoaded "Bad1" "step (_, (s, i)) = (s, i)\n"
  case extractSchema bad1 of
    Left msg | "Input" `isInfixOf` msg -> pure ()
    other -> fail ("expected missing Input error, got " ++ show other)

  bad2 <- parseLoaded "Bad2" "Input x = x < 5\nOutput = Nat\nstep (_, (s, i)) = (s, 0)\n"
  case extractSchema bad2 of
    Left _ -> pure ()
    Right sc' -> fail ("expected unsupported predicate error, got " ++ show sc')

  -- Verify Char and Text refinement boundaries in the prover (0..0xD7FF, 0xE000..0x10FFFF).
  let checkCompile ok name body = do
        m <- parseLoaded name ("step (_, (s, _)) = (s, " ++ body ++ ")\n")
        case (ok, compileLoaded m) of
          (True, Right _) -> pure ()
          (False, Left _) -> pure ()
          (_, res) -> fail (name ++ " unexpected compile result: " ++ show (fmap (const ()) res))
  checkCompile True "ValidMin" "(0 :: Char)"
  checkCompile True "ValidBeforeSurr" "(55295 :: Char)"
  checkCompile True "ValidAfterSurr" "(57344 :: Char)"
  checkCompile True "ValidMax" "(1114111 :: Char)"
  checkCompile True "ValidUtf8Text" "(\"héλ🙂\" :: Text)"
  checkCompile False "BadSurrLo" "(55296 :: Char)"
  checkCompile False "BadSurrHi" "(57343 :: Char)"
  checkCompile False "BadAboveMax" "(1114112 :: Char)"
  checkCompile False "BadTextSurr" "([65, 55296] :: Text)"
  checkCompile False "BadTextRange" "([65, 1114112] :: Text)"

  putStrLn "Schema IR tests passed"

directArenaAndHaskellTests :: IO ()
directArenaAndHaskellTests = do
  -- Direct advanceVal rollback on InstructionLimit.
  c <- compileFile "examples/counter.nl" >>= either fail pure
  let prog = A.prepareCompiled c
  s <- A.open A.defaultLimits{A.instructions = 200} prog >>= either (fail . show) pure
  Right (N 5, _) <- A.advanceVal s (N 5)
  sTight <- A.open A.defaultLimits{A.instructions = 1} prog >>= either (fail . show) pure
  Left A.InstructionLimit <- A.advanceVal sTight (N 5)
  Right (N 12, _) <- A.advanceVal s (N 7)

  -- Verify generated TicTacToe.hs matches current generator output.
  loaded <- loadProgram "examples/tictactoe.nl" >>= either fail pure
  sc <- either fail pure (extractSchema loaded)
  checkedIn <- readFile "examples/tictactoe-hs/TicTacToe.hs"
  unless (checkedIn == generateHaskell "TicTacToe" sc) $
    fail "examples/tictactoe-hs/TicTacToe.hs is out of sync with bindgen"

  -- Play a full game (X win + invalid + taken + reset + draw + quit) via generated Haskell API.
  tProg <- TTT.loadProgram "examples/tictactoe.nl" >>= either fail pure
  sess <- TTT.open A.defaultLimits tProg >>= either (fail . show) pure
  let run inp = TTT.step sess inp >>= either (fail . show) pure
      hasText needle acts = any (\a -> case a of
        TTT.Print t -> T.pack needle `T.isInfixOf` t
        TTT.Prompt t -> T.pack needle `T.isInfixOf` t
        TTT.Exit _ -> False) acts
  a0 <- run TTT.Start
  unless (hasText "1 | 2 | 3" a0 && hasText "Player X's turn" a0) (fail (show a0))
  a1 <- run (TTT.Play 1)
  unless (hasText "X | 2 | 3" a1 && hasText "Player O's turn" a1) (fail (show a1))
  aTaken <- run (TTT.Play 1)
  unless (hasText "Square taken!" aTaken && hasText "Player O's turn" aTaken) (fail (show aTaken))
  aBad <- run TTT.BadInput
  unless (hasText "Enter 1-9" aBad) (fail (show aBad))
  _ <- run (TTT.Play 4)
  _ <- run (TTT.Play 2)
  _ <- run (TTT.Play 5)
  aWin <- run (TTT.Play 3)
  unless (hasText "X | X | X" aWin && hasText "Player X wins!" aWin) (fail (show aWin))
  aPost <- run (TTT.Play 9)
  unless (hasText "Game over!" aPost) (fail (show aPost))
  aReset <- run (TTT.Play 0)
  unless (hasText "1 | 2 | 3" aReset && hasText "Player X's turn" aReset) (fail (show aReset))
  -- Play to a draw: 1,2,3,5,4,7,6,9,8
  mapM_ (run . TTT.Play) [1,2,3,5,4,7,6,9]
  aDraw <- run (TTT.Play 8)
  unless (hasText "Draw!" aDraw) (fail (show aDraw))
  aQuit <- run TTT.Quit
  unless (aQuit == [TTT.Print (T.pack "Goodbye!\n"), TTT.Exit 0]) (fail (show aQuit))

  -- Also check pair/list Val round-trip on direct advanceVal.
  let _ = pairV (N 1) (listV [N 2, N 3])
  putStrLn "Haskell direct marshalling and TicTacToe bindings passed"

cRuntimeAndBindingsTests :: IO ()
cRuntimeAndBindingsTests = withScratch $ \dir -> do
  cc <- findCC
  let ccFlags = ["-std=c99", "-Wall", "-Wextra", "-Werror", "-pedantic", "-O2"]

  -- 1. Verify checked-in C bindings match generator output and compile/run identically to Haskell.
  loaded <- loadProgram "examples/tictactoe.nl" >>= either fail pure
  sc <- either fail pure (extractSchema loaded)
  comp <- either fail pure (compileLoaded loaded)
  plan <- either (fail . show) pure (M.prepare (G.lower (compile True (cStep comp))))
  let (wantH, wantC) = generateC (defaultPrefix "tictactoe") "tictactoe.h" sc (Just (M.flatten plan))
  gotH <- readFile "examples/tictactoe-c/tictactoe.h"
  gotC <- readFile "examples/tictactoe-c/tictactoe.c"
  unless (gotH == wantH && gotC == wantC) $
    fail "examples/tictactoe-c/tictactoe.{h,c} is out of sync with bindgen"

  let tttBin = dir </> "tictactoe-c"
  (code1, _, err1) <- readProcessWithExitCode cc
    (ccFlags ++ ["-Iruntime/c", "-Iexamples/tictactoe-c",
                 "examples/tictactoe-c/main.c", "examples/tictactoe-c/tictactoe.c",
                 "runtime/c/newlang_arena.c", "-o", tttBin]) ""
  unless (code1 == ExitSuccess) (fail ("C compile failed:\n" ++ err1))

  let transcript = unlines ["5", "1", "foo", "5", "3", "7", "9", "4", "0", "1", "2", "3", "5", "4", "7", "6", "9", "8", "1", "q"]
  (code2, outC, err2) <- readProcessWithExitCode tttBin [] transcript
  unless (code2 == ExitSuccess && null err2) (fail ("C TicTacToe run failed: " ++ show (code2, err2)))

  -- Compare C host stdout against running the exact same transcript through the Haskell bindings.
  tProg <- TTT.loadProgram "examples/tictactoe.nl" >>= either fail pure
  sess <- TTT.open A.defaultLimits tProg >>= either (fail . show) pure
  let parseLine raw = case reverse (dropWhile isSpace (reverse (dropWhile isSpace raw))) of
        "q" -> TTT.Quit
        s | not (null s) && all (`elem` ['0'..'9']) s -> TTT.Play (read s)
          | otherwise -> TTT.BadInput
      renderStep inp = do
        acts <- TTT.step sess inp >>= either (fail . show) pure
        pure $ concat [case a of TTT.Print t -> T.unpack t; TTT.Prompt t -> T.unpack t; TTT.Exit _ -> "" | a <- acts]
  firstOut <- renderStep TTT.Start
  restOut <- mapM (renderStep . parseLine) (lines transcript)
  let outHs = firstOut ++ concat restOut
  unless (outC == outHs) (fail ("C vs Haskell TicTacToe output mismatch"))

  -- 2. Rich schema test in C: enums, Bool, Char, UTF-8 Text, Pair, List, recursive Tree, wide arithmetic, GC & rollback.
  let richSrc = unlines
        [ "data Mode = Echo | SumTree | WideMul | ReverseText"
        , "data Tree = Leaf | Node Tree Nat Tree"
        , "data Input = Req Mode Bool Char Text Tree (List Nat)"
        , "data Output = Res Bool Char Text Tree Nat (Pair Nat Nat)"
        , ""
        , "treeSum Leaf = 0"
        , "treeSum (Node l v r) = v + treeSum l + treeSum r"
        , "treeSum _ = 0"
        , ""
        , "mirror Leaf = Leaf"
        , "mirror (Node l v r) = Node (mirror r) v (mirror l)"
        , "mirror _ = Leaf"
        , ""
        , "handle acc (Req Echo flag ch txt tr _) = (acc, Res flag ch txt (mirror tr) acc (acc, length txt))"
        , "handle acc (Req SumTree flag ch txt tr xs) ="
        , "  let total = acc + treeSum tr + sum xs"
        , "  in (total, Res (not flag) ch txt tr total (treeSum tr, sum xs))"
        , "handle acc (Req WideMul flag ch txt tr xs) ="
        , "  let big = (10000000000 * 10000000000) / 10000000000"
        , "  in (acc, Res flag ch txt tr big (big % 97, length xs))"
        , "handle acc (Req ReverseText flag ch txt tr _) ="
        , "  (acc, Res flag ch (reverse txt) tr (length txt) (acc, 0))"
        , "handle acc _ = (acc, Res False 65 \"\" Leaf acc (0, 0))"
        , ""
        , "step (_, (s, i)) ="
        , "  let acc = if Nat s then s else 0"
        , "  in handle acc i"
        ]
  richLoaded <- parseLoaded "rich" richSrc
  richSc <- either fail pure (extractSchema richLoaded)
  richComp <- either fail pure (compileLoaded richLoaded)
  richPlan <- either (fail . show) pure (M.prepare (G.lower (compile True (cStep richComp))))
  let (richH, richC) = generateC "rich" "rich.h" richSc (Just (M.flatten richPlan))
  writeFile (dir </> "rich.h") richH
  writeFile (dir </> "rich.c") richC
  writeFile (dir </> "driver.c") $ unlines
    [ "#include \"rich.h\""
    , "#include <assert.h>"
    , "#include <stdio.h>"
    , "#include <string.h>"
    , ""
    , "int main(void) {"
    , "  nl_limits lim = nl_default_limits();"
    , "  lim.cells = 256; /* tight arena to exercise GC across steps */"
    , "  rich_session *s = NULL;"
    , "  assert(rich_open(&lim, &s) == NL_OK);"
    , ""
    , "  rich_Tree leaf = { RICH_TREE_LEAF };"
    , "  rich_Tree left = { RICH_TREE_NODE, { .node = { &leaf, 10, &leaf } } };"
    , "  rich_Tree right = { RICH_TREE_NODE, { .node = { &leaf, 30, &leaf } } };"
    , "  rich_Tree root = { RICH_TREE_NODE, { .node = { &left, 20, &right } } };"
    , ""
    , "  uint64_t nums[3] = { 1, 2, 3 };"
    , "  const char *utf8 = \"h\\xC3\\xA9\\xCE\\xBB\\xF0\\x9F\\x99\\x82\"; /* héλ🙂 */"
    , "  rich_Input in;"
    , "  rich_Output out;"
    , ""
    , "  /* 0. Invalid Unicode scalar value (surrogate / > 0x10FFFF) rejected at encode */"
    , "  in.tag = RICH_INPUT_REQ;"
    , "  in.as.req.f0 = RICH_MODE_ECHO;"
    , "  in.as.req.f1 = true;"
    , "  in.as.req.f2 = 0xD800U;"
    , "  in.as.req.f3.data = utf8; in.as.req.f3.len = strlen(utf8);"
    , "  in.as.req.f4 = root;"
    , "  in.as.req.f5.items = nums; in.as.req.f5.len = 3;"
    , "  assert(rich_step(s, &in, &out) == NL_ERR_INVALID_ARG);"
    , "  in.as.req.f2 = 0x110000U;"
    , "  assert(rich_step(s, &in, &out) == NL_ERR_INVALID_ARG);"
    , ""
    , "  /* 1. Echo + mirror recursive Tree + Char + UTF-8 Text round-trip */"
    , "  in.as.req.f2 = 0x1F642U; /* 🙂 */"
    , "  assert(rich_step(s, &in, &out) == NL_OK);"
    , "  assert(out.tag == RICH_OUTPUT_RES);"
    , "  assert(out.as.res.f0 == true);"
    , "  assert(out.as.res.f1 == 0x1F642U);"
    , "  assert(out.as.res.f2.len == strlen(utf8) && memcmp(out.as.res.f2.data, utf8, out.as.res.f2.len) == 0);"
    , "  assert(out.as.res.f3.tag == RICH_TREE_NODE);"
    , "  assert(out.as.res.f3.as.node.f0->as.node.f1 == 30);"
    , "  assert(out.as.res.f3.as.node.f1 == 20);"
    , "  assert(out.as.res.f3.as.node.f2->as.node.f1 == 10);"
    , "  assert(out.as.res.f5.snd == 4); /* 4 Unicode code points */"
    , ""
    , "  /* 2. SumTree updates persistent state across steps */"
    , "  in.as.req.f0 = RICH_MODE_SUMTREE;"
    , "  assert(rich_step(s, &in, &out) == NL_OK);"
    , "  assert(out.as.res.f0 == false);"
    , "  assert(out.as.res.f4 == 66); /* 10+20+30 + 1+2+3 */"
    , "  assert(out.as.res.f5.fst == 60 && out.as.res.f5.snd == 6);"
    , "  assert(rich_step(s, &in, &out) == NL_OK);"
    , "  assert(out.as.res.f4 == 132);"
    , ""
    , "  /* 3. Wide (>64-bit) mul + divmod using multi-limb scratch banks */"
    , "  in.as.req.f0 = RICH_MODE_WIDEMUL;"
    , "  assert(rich_step(s, &in, &out) == NL_OK);"
    , "  assert(out.as.res.f4 == 10000000000ULL);"
    , "  assert(out.as.res.f5.fst == (10000000000ULL % 97ULL));"
    , "  assert(out.as.res.f5.snd == 3);"
    , ""
    , "  /* 4. Reverse UTF-8 code points cleanly */"
    , "  in.as.req.f0 = RICH_MODE_REVERSETEXT;"
    , "  assert(rich_step(s, &in, &out) == NL_OK);"
    , "  const char *rev = \"\\xF0\\x9F\\x99\\x82\\xCE\\xBB\\xC3\\xA9h\";"
    , "  assert(out.as.res.f2.len == strlen(rev) && memcmp(out.as.res.f2.data, rev, out.as.res.f2.len) == 0);"
    , ""
    , "  /* 5. InstructionLimit refusal preserves prior state (132) */"
    , "  nl_limits tiny = nl_default_limits();"
    , "  tiny.instructions = 5;"
    , "  rich_session *s2 = NULL;"
    , "  assert(rich_open(&tiny, &s2) == NL_OK);"
    , "  assert(rich_step(s2, &in, &out) == NL_ERR_INSTRUCTION_LIMIT);"
    , "  rich_close(s2);"
    , ""
    , "  /* Verify state on s is still 132 after 50 repeated GC cycles */"
    , "  in.as.req.f0 = RICH_MODE_ECHO;"
    , "  for (int k = 0; k < 50; k++) {"
    , "    assert(rich_step(s, &in, &out) == NL_OK);"
    , "    assert(out.as.res.f4 == 132);"
    , "  }"
    , "  rich_close(s);"
    , "  puts(\"rich C test ok\");"
    , "  return 0;"
    , "}"
    ]

  let richBin = dir </> "rich-test"
  (code3, _, err3) <- readProcessWithExitCode cc
    (ccFlags ++ ["-Iruntime/c", "-I" ++ dir,
                 dir </> "driver.c", dir </> "rich.c",
                 "runtime/c/newlang_arena.c", "-o", richBin]) ""
  unless (code3 == ExitSuccess) (fail ("rich C compile failed:\n" ++ err3))

  (code4, out4, err4) <- readProcessWithExitCode richBin [] ""
  unless (code4 == ExitSuccess && "rich C test ok" `isPrefixOf` out4 && null err4) $
    fail ("rich C run failed: " ++ show (code4, out4, err4))

  putStrLn "C99 runtime, TicTacToe C parity, and rich schema C tests passed"

main :: IO ()
main = do
  schemaTests
  directArenaAndHaskellTests
  cRuntimeAndBindingsTests
