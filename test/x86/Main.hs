module Main (main) where

import qualified Backend.Arena.Graph as G
import qualified Backend.X86 as X86
import Backend.X86.ELF (ElfInput(..), buildElfObject)
import Backend.X86.Encode
import Backend.X86.IR (validXGraph)
import Backend.X86.Opt (optimize)
import Control.Exception (bracket)
import Control.Monad (forM_, unless)
import Core.Eval (evalWith)
import Core.Library (addT, divmodT, eqT, ltT, monusT, mulT)
import Core.Term (Term(..), cond, go, suc)
import Core.Text (printTerm)
import Core.Value (Val(..), nodeCount, pairV, showVal, sndV, zeroV, fstV)
import Data.Bits (bit)
import qualified Data.ByteString as BS
import Data.List (isInfixOf, isPrefixOf, isSuffixOf, sort)
import Surface.Compile (cStep, compileFile)
import System.Directory
  ( createDirectory, findExecutable, getTemporaryDirectory, listDirectory
  , removeDirectoryRecursive, removeFile
  )
import System.Exit (ExitCode(..))
import System.FilePath ((</>), takeBaseName)
import System.IO (hClose, openTempFile)
import System.Process (readProcessWithExitCode)

withScratch :: (FilePath -> IO a) -> IO a
withScratch = bracket make removeDirectoryRecursive
  where
    make = do
      tmp <- getTemporaryDirectory
      (path, h) <- openTempFile tmp "newlang-x86-test"
      hClose h
      removeFile path
      createDirectory path
      pure path

-- Pre-compile runtime/c/newlang_arena.c and newlang_host.c once for fast linking across fixtures.
data LinkEnv = LinkEnv
  { leCC    :: !FilePath
  , leArena :: !FilePath
  , leHost  :: !FilePath
  }

prepareLinkEnv :: FilePath -> IO LinkEnv
prepareLinkEnv dir = do
  cc <- X86.findCCompiler >>= either fail pure
  let arenaObj = dir </> "newlang_arena.o"
      hostObj  = dir </> "newlang_host.o"
      flags    = ["-std=c99", "-pthread", "-Wall", "-Wextra", "-Werror", "-pedantic", "-O2", "-Iruntime/c"]
  (c1, _, e1) <- readProcessWithExitCode cc (flags ++ ["-c", "runtime/c/newlang_arena.c", "-o", arenaObj]) ""
  unless (c1 == ExitSuccess) (fail ("compiling runtime failed:\n" ++ e1))
  (c2, _, e2) <- readProcessWithExitCode cc (flags ++ ["-c", "runtime/c/newlang_host.c", "-o", hostObj]) ""
  unless (c2 == ExitSuccess) (fail ("compiling host failed:\n" ++ e2))
  pure (LinkEnv cc arenaObj hostObj)

linkFast :: LinkEnv -> FilePath -> FilePath -> X86.Artifact -> IO FilePath
linkFast env dir name art = do
  let objPath = dir </> (name ++ ".o")
      exePath = dir </> name
  X86.writeObject objPath art
  (code, _, err) <- readProcessWithExitCode (leCC env) ["-pthread", objPath, leArena env, leHost env, "-o", exePath] ""
  unless (code == ExitSuccess) (fail ("linking " ++ name ++ " failed:\n" ++ err))
  pure exePath

-- 1. Verify direct x86-64 instruction encoding & ELF64 object layout with objdump/readelf.
encodingAndElfTests :: FilePath -> IO ()
encodingAndElfTests dir = do
  let lbl1 = Label 0
      lbl2 = Label 1
      insts =
        [ Push RBP, Push RBX, Push R12, Push R13, Push R14, Push R15
        , SubRI RSP 40
        , MovImm64 RAX 0
        , MovImm64 RCX 0x12345678
        , MovImm64 RDX 0xFFFFFFFFFFFFFF80
        , MovImm64 R8  0x8000000000000001
        , MovRR R9 R15
        , Load64 RAX (MBase RBP 0)
        , Load64 R10 (MBase R13 0)
        , Load64 R11 (MBase RSP 16)
        , Load64 R12 (MBase R12 256)
        , Store64 (MIndex R12 RAX 8 0) R8
        , Load64 RBX (MIndex R13 RAX 8 0)
        , Load64 RDX (MIndex R13 R12 4 128)
        , Load32Z RAX (MBase RBP 40)
        , Load32S RAX (MBase RBP 40)
        , Store32 (MBase RBP 40) RCX
        , IncMem32 (MBase RBP 48)
        , Lea RAX (MBase RAX (-1))
        , AddRR RAX RCX, SubRR RAX RCX, AddRI R14 16, SubRI R14 512
        , IncR R9, DecR R10
        , OrRR RDX RCX, AndRR RDX RCX, XorRR RDX RCX, XorRR32 RAX RAX
        , ShrRI RCX 62, ShlRI RCX 2
        , BtRI RAX 62, BtsRI RAX 63, BtrRI RAX 63
        , TestRR R8 R8, TestRR32 RAX RAX
        , CmpRR RDX RCX, CmpRR32 RAX RDX, CmpRI R8 100, CmpRI32 RCX 2
        , MulR RCX, DivR RCX
        , Cmov CCNE RAX RDX, Cmov32 CCG RDX RAX, SetCCAl CCB, SetCCAl CCE
        , Jcc CCS lbl1
        , Jmp lbl2
        , LabelDef lbl1
        , CallExt "nl_x86_alloc_pair"
        , LabelDef lbl2
        , AddRI RSP 40
        , Pop R15, Pop R14, Pop R13, Pop R12, Pop RBX, Pop RBP
        , Ret
        ]
      enc = encode insts
      elf = buildElfObject ElfInput
        { elfPrefix    = "enc_test"
        , elfText      = encBytes enc
        , elfRelocs    = encRelocs enc
        , elfSlots     = 8
        , elfSites     = 2
        , elfFuelSlots = 1
        , elfBitmap    = [0x03, 0x05]
        , elfIndices   = Just [0, 1]
        }
      objPath = dir </> "enc_test.o"
  BS.writeFile objPath elf
  mObjdump <- findExecutable "objdump"
  case mObjdump of
    Nothing -> pure ()
    Just od -> do
      (code, out, err) <- readProcessWithExitCode od ["-d", "-r", "-M", "intel", objPath] ""
      unless (code == ExitSuccess && null err) (fail ("objdump failed: " ++ err))
      unless (not ("(bad)" `isInfixOf` out) && "enc_test_dispatch" `isInfixOf` out
              && "R_X86_64_PLT32" `isInfixOf` out && "nl_x86_alloc_pair" `isInfixOf` out)
        (fail ("unexpected objdump output:\n" ++ out))
  mReadelf <- findExecutable "readelf"
  case mReadelf of
    Nothing -> pure ()
    Just re -> do
      (code, out, err) <- readProcessWithExitCode re ["-s", "-r", objPath] ""
      unless (code == ExitSuccess && null err) (fail ("readelf failed: " ++ err))
      unless ("enc_test_native_prog" `isInfixOf` out && "R_X86_64_64" `isInfixOf` out)
        (fail ("unexpected readelf output:\n" ++ out))
  putStrLn "x86-64 encoder and ELF64 object checks passed"

-- 2. Differential parity across ALL passing test/cases/*.surface fixtures.
fixtureTests :: LinkEnv -> FilePath -> IO ()
fixtureTests env dir = do
  files <- sort . filter (\s -> take 1 s >= "a" && ".surface" `isSuffixOf` s) <$> listDirectory "test/cases"
  let checkOne file = do
        let path = "test/cases" </> file
        src <- readFile path
        let directive pfx = [drop (length pfx) l | l <- lines src, pfx `isPrefixOf` l]
            inputs = directive "-- input: "
            outputs = directive "-- output: "
        if not (null (directive "-- expect-error: "))
          then pure (0 :: Int, 0 :: Int)
          else do
            term <- cStep <$> (compileFile path >>= either fail pure)
            let rawG = G.lowerTerm term
                optG = optimize rawG
            unless (validXGraph optG) (fail (path ++ ": invalid optimized XGraph"))
            art <- either (fail . show) pure (X86.compileTerm "nl_main" term)
            exe <- linkFast env dir (takeBaseName file) art
            let stdinData = unlines inputs
                wantOut   = unlines outputs
            (code, out, err) <- readProcessWithExitCode exe [] stdinData
            unless (code == ExitSuccess && out == wantOut && null err) $
              fail (path ++ " x86 mismatch:\nexpected:\n" ++ wantOut ++ "\ngot:\n" ++ out ++ "\nstderr:\n" ++ err)
            pure (1, length inputs)
  res <- mapM checkOne files
  let progs = sum (map fst res)
      recs  = sum (map snd res)
  unless (progs > 0 && recs > 0) (fail "no fixtures checked")
  putStrLn ("x86-64 differential fixtures passed (" ++ show progs ++ " programs, " ++ show recs ++ " records)")

-- 3. Wide multi-limb arithmetic, non-numeral ops, wide fuel, and cold PackTree exhaustion.
edgeCaseTests :: LinkEnv -> FilePath -> IO ()
edgeCaseTests env dir = do
  let runTerm name term args vals = do
        art <- either (fail . show) pure (X86.compileTerm "nl_main" term)
        exe <- linkFast env dir name art
        let stdinData = unlines (map showVal vals)
        (code, out, err) <- readProcessWithExitCode exe args stdinData
        let oracle _ [] = []
            oracle s (i:is) =
              let b = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)
                  r = evalWith True term b
              in showVal (sndV r) : oracle (fstV r) is
            want = unlines (oracle zeroV vals)
        unless (code == ExitSuccess && out == want && null err) $
          fail (name ++ " mismatch:\nexpected:\n" ++ want ++ "\ngot:\n" ++ out ++ "\nstderr:\n" ++ err)

  let valIn = Comp Snd Snd
      keepOp op = Pair (Comp Snd Fst) (Comp valIn op)
      maxImm = N (bit 63 - 1)
      big1   = N (bit 63)
      big2   = N (bit 64 + 17)
      huge1  = N (bit 192 + 9)
      huge2  = N (bit 128 + 3)
      listA  = pairV (N 1) (pairV (N 2) (N 3))
      listB  = pairV (N 5) (N 0)

  -- All 6 intrinsics on immediates, 2^63 boundary, >192-bit wide limbs, and non-numeral pairs!
  let arithInputs =
        [ pairV (N 0) (N 0)
        , pairV (N 7) (N 0)
        , pairV (N 0) (N 7)
        , pairV (N 19) (N 5)
        , pairV maxImm (N 0)
        , pairV maxImm (N 1)
        , pairV maxImm maxImm
        , pairV big1 (N 1)
        , pairV big2 big1
        , pairV huge1 huge2
        , pairV huge2 huge1
        , pairV listA (N 3)
        , pairV (N 4) listA
        , pairV listA listB
        ]
  forM_ [ ("add", addT), ("monus", monusT), ("mul", mulT)
        , ("lt", ltT), ("eq", eqT), ("divmod", divmodT) ] $ \(nm, op) ->
    runTerm ("prim_" ++ nm) (keepOp op) [] arithInputs

  -- Rebuild the operand pair to exercise fused binary monus on underflow.
  runTerm "fused_monus" (keepOp (Comp (Pair Snd Fst) monusT)) []
    [pairV (N 2) (N 1), pairV (N 2) (N 2), pairV (N 2) (N 3)]

  -- Boundary succ (2^63 - 1 -> 2^63) and snd (2^63 -> 2^63 - 1) and wide snd (2^128 -> 2^128 - 1).
  runTerm "succ_snd"
    (Pair (Comp Snd Fst) (Pair (Comp valIn suc) (Comp valIn Snd)))
    []
    [N 0, N 1, maxImm, big1, N (bit 128), pairV (N 42) (N 99)]

  -- Wide-fuel loop (fuel = 2^70, exercises nl_x86_back_tail with multi-limb fuel) + pair fuel!
  -- Loop body stops when state >= 5, else increments state.
  let wideLoop =
        let stopCond = Comp (Pair Id (Comp Zero (Comp suc (Comp suc (Comp suc (Comp suc suc)))))) ltT
            body = cond stopCond (Pair Zero Id) (go suc)
            lp = Comp (Pair valIn Zero) (Repeat body)
        in Pair (Comp Snd Fst) lp
  runTerm "wide_fuel" wideLoop [] [N 0, N 3, N 10, N (bit 70), pairV (N 9) (pairV (N 8) (N 7))]

  -- Two outer sites share a body which itself calls an inner body twice.
  -- Keep the first answer and both loops' fuels live across collections.
  let bump = Pair (Comp Fst suc) (Comp Snd Snd)
      inner = Comp (Pair (natTerm 2) Id) (Repeat (go bump))
      outer = Repeat (cond Snd (Pair Zero Id) (go (Comp inner inner)))
      twins = keepOp (Pair outer (Comp (Pair Fst (Comp Snd (Pair Snd Fst))) outer))
      input fuel a b = pairV (N fuel) (pairV (N a) (N b))
  unless (length (G.lowerModule twins) == 3 && length (G.lowerModule (keepOp inner)) == 1)
    (fail "expected one function per repeated body and an inline private loop")
  let sharedCore = dir </> "shared.core"
  writeFile sharedCore (printTerm "step" twins)
  (code,asm,err) <- readProcessWithExitCode "newlang"
    ["compile",sharedCore,"--emit","asm","--name","shared"] ""
  let symbols = filter ("shared_" `isPrefixOf`) (lines asm)
  unless (code == ExitSuccess && null err && "call nl_x86_call" `isInfixOf` asm &&
          symbols == ["shared_dispatch:", "shared_body_1:", "shared_body_2:"])
    (fail ("shared assembly listing: " ++ show (code,symbols,err)))
  runTerm "shared" twins ["--cells","32"]
    [input 0 1 2, input 1 3 5, input 100 80 90, input (bit 70) 21 30,
     input 2 0 7, pairV listA (pairV big1 (N 5))]

  -- A tree of repeated bodies has linear code size. Evaluating at zero
  -- fuel also checks the cold exit without executing the exponential work.
  let nest t = Comp (Pair (natTerm 1) Id) (Repeat (go (Comp t t)))
      deep = iterate nest inner !! 18
      diamond = keepOp (Comp (Pair Id Id) (Repeat (go (Comp deep deep))))
  art <- either (fail . show) pure (X86.compileTerm "nl_main" diamond)
  unless (length (X86.artBodies art) == 20 && X86.stLoops (X86.artStats art) == 39)
    (fail "repeated bodies expanded during native compilation")
  exe <- linkFast env dir "diamond" art
  result <- readProcessWithExitCode exe [] "0\n"
  unless (result == (ExitSuccess,"0\n","")) (fail ("zero fuel: " ++ show result))

  -- Cold PackTree materialization on fuel==0 at Enter AND fuel exhaustion at Back!
  -- Loop with 4-element balanced state ((a, b), (c, d)) that runs `fuel` steps rotating elements.
  let rotateStep =
        let a = Comp Fst Fst
            b = Comp Fst Snd
            c = Comp Snd Fst
            d = Comp Snd Snd
        in go (Pair (Pair b c) (Pair d a))
      packInit = Pair (Pair (natTerm 1) (natTerm 2)) (Pair (natTerm 3) (natTerm 4))
      packTerm = Pair (Comp Snd Fst) (Comp (Pair valIn packInit) (Repeat rotateStep))
  -- Test fuel=0 (Enter cold PackTree!), fuel=1,2,3,4,5 (Back exhaustion cold PackTree!),
  -- AND with tight --cells 24 so GC triggers during cold materialization!
  runTerm "pack_tree" packTerm ["--cells", "24"] [N 0, N 1, N 2, N 3, N 4, N 5]

  putStrLn "x86-64 wide arithmetic, non-numeral, wide-fuel, and PackTree tests passed"
  where
    natTerm :: Int -> Term
    natTerm 0 = Zero
    natTerm k = Comp (natTerm (k - 1)) suc

-- 4. Tight-arena GC stress, instruction limit, refusal rollback, and --state seeding.
gcAndRollbackTests :: LinkEnv -> FilePath -> IO ()
gcAndRollbackTests env dir = do
  -- Tight GC stress on examples/counter.surface, examples/sumlist.surface, examples/tree.surface, test/cases/ok_fib.surface
  counterTerm <- cStep <$> (compileFile "examples/counter.surface" >>= either fail pure)
  counterArt  <- either (fail . show) pure (X86.compileTerm "nl_main" counterTerm)
  counterExe  <- linkFast env dir "counter_gc" counterArt

  -- Seeding + streaming + rollback on every error kind.
  let expect args inp wantCode wantOut errSubstrs = do
        (code, out, err) <- readProcessWithExitCode counterExe args inp
        let errOk = if null errSubstrs then null err else all (`isInfixOf` err) errSubstrs
        unless (code == wantCode && out == wantOut && errOk) $
          fail ("counter " ++ show args ++ " expected " ++ show (wantCode, wantOut, errSubstrs)
                ++ " got " ++ show (code, out, err))

  expect ["--state", "5"] "1\n2\n3\n" ExitSuccess "6\n8\n11\n" []
  expect [] " \t\r\n1\r\n\r\n 2\r\n3" ExitSuccess "1\n3\n6\n" []
  expect ["--instructions", "0"] "1\n" (ExitFailure 1) "" ["InstructionLimit"]
  expect ["--input-bytes", "3"] "1\n \t 9unread\n2\n" (ExitFailure 1) "1\n3\n" ["line 2 (InputLimit)"]
  expect ["--parse-slots", "2"] "1\n[1,2,3]\n2\n" (ExitFailure 1) "1\n3\n" ["line 2 (ParseStackFull)"]
  expect ["--cells", "8"] "1\n[1,2,3,4,5,6,7,8,9]\n2\n" (ExitFailure 1) "1\n3\n" ["line 2 (InputTooLarge)"]
  expect ["--bank-words", "1"] "1\n18446744073709551616\n2\n" (ExitFailure 1) "1\n3\n" ["line 2 (ScratchExhausted)"]
  expect ["--output-bytes", "1"] "1\n12\n2\n" (ExitFailure 1) "1\n3\n" ["line 2 (OutputLimit)"]
  expect [] "1\n[\n2\n" (ExitFailure 1) "1\n" ["line 2 (InvalidSyntax)"]

  -- Tight GC stress on map_square (allocates pairs inside loops repeatedly!) with tiny --cells 64.
  mapTerm <- cStep <$> (compileFile "test/cases/ok_map_square.surface" >>= either fail pure)
  mapArt  <- either (fail . show) pure (X86.compileTerm "nl_main" mapTerm)
  mapExe  <- linkFast env dir "map_gc" mapArt
  let mapInput = unlines (replicate 40 "[1, 2, 3, 4, 5, 6]")
      mapWant  = unlines (replicate 40 "[4, 7, 12, 19, 28, 39]")
  (mc, mo, me) <- readProcessWithExitCode mapExe ["--cells", "64"] mapInput
  unless (mc == ExitSuccess && mo == mapWant && null me) $
    fail ("tight GC map_square failed: " ++ show (mc, take 200 mo, me))

  -- Tight GC stress on examples/tictactoe.surface (complex state machine, text, lists, deep branches).
  tttTerm <- cStep <$> (compileFile "examples/tictactoe.surface" >>= either fail pure)
  tttArt  <- either (fail . show) pure (X86.compileTerm "nl_main" tttTerm)
  tttExe  <- linkFast env dir "ttt_gc" tttArt
  let tttInputs = "(0, 0)\n(1, [5])\n(1, [1])\n(1, [5])\n(1, [3])\n(1, [7])\n(1, [9])\n(1, [4])\n(1, [0])\n(2, 0)\n"
  (tc, to, te) <- readProcessWithExitCode tttExe ["--cells", "512"] tttInputs
  unless (tc == ExitSuccess && null te && length (lines to) == 10) $
    fail ("tight GC tictactoe failed: " ++ show (tc, to, te))
  -- Compare exact output against `newlang stream --backend arena`!
  (ac, ao, ae) <- readProcessWithExitCode "newlang" ["stream", "examples/tictactoe.surface", "--backend", "arena"] tttInputs
  unless (ac == ExitSuccess && null ae && to == ao) $
    fail ("tictactoe x86 vs arena mismatch!")

  -- Work in a shared function is charged against its caller's remaining
  -- budget. A refusal must restore both the frame and the next step's budget.
  let two = Pair Zero (Pair Zero Zero)
      inc = Comp (Pair two Id) (Repeat (go (Pair (Comp Fst suc) Snd)))
      repeated = Repeat (go (Comp inc inc))
      apply n = Comp (Pair n (Pair Zero Zero)) repeated
      budgetTerm = Pair (Comp Snd Fst) (Pair (apply (Comp Snd Snd)) (apply Zero))
  budgetArt <- either (fail . show) pure (X86.compileTerm "nl_main" budgetTerm)
  budgetExe <- linkFast env dir "shared_budget" budgetArt
  (bc,bo,be) <- readProcessWithExitCode budgetExe ["--instructions","200"] "1\n10\n1\n"
  unless (bc == ExitFailure 1 && bo == "((4, 0), 1)\n((4, 0), 1)\n" && "line 2 (InstructionLimit)" `isInfixOf` be)
    (fail ("shared instruction accounting: " ++ show (bc,bo,be)))

  -- InstructionLimit refusal mid-loop preserves state.
  gcdTerm <- cStep <$> (compileFile "examples/gcd.surface" >>= either fail pure)
  gcdArt  <- either (fail . show) pure (X86.compileTerm "nl_main" gcdTerm)
  gcdExe  <- linkFast env dir "gcd_lim" gcdArt
  -- Consecutive Fibonacci numbers (F40, F39) take 39 Euclid steps (> 30 instructions).
  (gc, go', ge) <- readProcessWithExitCode gcdExe ["--instructions", "30"] "(12, 18)\n(102334155, 63245986)\n(21, 14)\n"
  unless (gc == ExitFailure 1 && go' == "6\n7\n" && "line 2 (InstructionLimit)" `isInfixOf` ge) $
    fail ("gcd InstructionLimit failed: " ++ show (gc, go', ge))

  putStrLn "x86-64 tight GC stress, rollback, and limit parity checks passed"

-- 5. CLI integration (`newlang compile` for exe, obj, asm, and .core input) + C library .o linking.
cliAndCLinkTests :: FilePath -> IO ()
cliAndCLinkTests dir = do
  -- Test `newlang compile --emit exe` end-to-end (using embedded C runtime via TH!).
  let gcdBin = dir </> "gcd_cli"
  (c1, o1, e1) <- readProcessWithExitCode "newlang" ["compile", "examples/gcd.surface", "-o", gcdBin] ""
  unless (c1 == ExitSuccess && null e1 && "self-hosted functions" `isInfixOf` o1) $
    fail ("newlang compile exe failed: " ++ show (c1, o1, e1))
  (c2, o2, e2) <- readProcessWithExitCode gcdBin [] "(48, 18)\n(1071, 462)\n"
  unless (c2 == ExitSuccess && o2 == "6\n21\n" && null e2) $
    fail ("compiled gcd binary failed: " ++ show (c2, o2, e2))
  let seedBin = dir </> "gcd_seed"
  (cs, os, es) <- readProcessWithExitCode "newlang" ["compile","--seed","examples/gcd.surface","-o",seedBin] ""
  unless (cs == ExitSuccess && null es && "slots in registers" `isInfixOf` os) $
    fail ("selecting the seed failed: " ++ show (cs,os,es))
  seedRun <- readProcessWithExitCode seedBin [] "(48, 18)\n(1071, 462)\n"
  unless (seedRun == (c2,o2,e2)) (fail ("seed and default disagree: " ++ show seedRun))

  -- Test `newlang compile` on a `.core` file!
  let coreFile = dir </> "counter.core"
      coreBin  = dir </> "counter_core"
  counterTerm <- cStep <$> (compileFile "examples/counter.surface" >>= either fail pure)
  writeFile coreFile (printTerm "step" counterTerm)
  (c3, _, e3) <- readProcessWithExitCode "newlang" ["compile", coreFile, "-o", coreBin] ""
  unless (c3 == ExitSuccess && null e3) (fail ("compile .core failed: " ++ e3))
  (c4, o4, e4) <- readProcessWithExitCode coreBin ["--state", "10"] "5\n7\n"
  unless (c4 == ExitSuccess && o4 == "15\n22\n" && null e4) (fail ("core bin failed: " ++ show (c4, o4, e4)))

  -- Test `newlang compile --emit asm`.
  (c5, o5, e5) <- readProcessWithExitCode "newlang" ["compile", "examples/gcd.surface", "--emit", "asm", "--name", "my_gcd"] ""
  unless (c5 == ExitSuccess && null e5 && "my_gcd_dispatch:" `isInfixOf` o5 && "div rcx" `isInfixOf` o5) $
    fail ("compile --emit asm failed: " ++ show (c5, take 200 o5, e5))

  -- Test `newlang compile --emit obj` linked directly into a custom C host program!
  let objPath = dir </> "my_sum.o"
      drvC    = dir </> "c_driver.c"
      drvBin  = dir </> "c_driver"
  (c6, o6, e6) <- readProcessWithExitCode "newlang" ["compile", "examples/sumlist.surface", "--emit", "obj", "--name", "my_sum", "-o", objPath] ""
  unless (c6 == ExitSuccess && null e6 && "self-hosted functions" `isInfixOf` o6)
    (fail ("compile --emit obj failed: " ++ show (c6,o6,e6)))
  writeFile drvC $ unlines
    [ "#include \"newlang_arena.h\""
    , "#include <assert.h>"
    , "#include <stdio.h>"
    , "extern const nl_native_program my_sum_native_prog;"
    , "int main(void) {"
    , "  nl_limits lim = nl_default_limits();"
    , "  nl_session *s = NULL;"
    , "  assert(nl_session_open_native(&my_sum_native_prog, &lim, &s) == NL_OK);"
    , "  nl_val xs = 0;"
    , "  for (uint64_t i = 100; i >= 1; i--) {"
    , "    assert(nl_val_pair(s, i, xs, &xs) == NL_OK);"
    , "  }"
    , "  nl_val out = 0;"
    , "  assert(nl_session_step_val(s, xs, &out) == NL_OK);"
    , "  uint64_t ans = 0;"
    , "  assert(nl_val_as_u64(s, out, &ans) == NL_OK);"
    , "  assert(ans == 5050ULL);"
    , "  nl_session_commit(s);"
    , "  nl_session_close(s);"
    , "  puts(\"c-obj-link ok\");"
    , "  return 0;"
    , "}"
    ]
  cc <- X86.findCCompiler >>= either fail pure
  (c7, _, e7) <- readProcessWithExitCode cc
    ["-std=c99", "-pthread", "-Wall", "-Wextra", "-Werror", "-O2", "-Iruntime/c",
     drvC, objPath, "runtime/c/newlang_arena.c", "-o", drvBin] ""
  unless (c7 == ExitSuccess) (fail ("C driver link failed:\n" ++ e7))
  (c8, o8, e8) <- readProcessWithExitCode drvBin [] ""
  unless (c8 == ExitSuccess && "c-obj-link ok" `isPrefixOf` o8 && null e8) $
    fail ("C driver run failed: " ++ show (c8, o8, e8))

  -- Test CLI error handling.
  (cBad, _, eBad) <- readProcessWithExitCode "newlang" ["compile", "examples/gcd.surface", "--emit", "bogus"] ""
  unless (cBad == ExitFailure 1 && "unknown --emit target" `isInfixOf` eBad) $
    fail ("expected unknown --emit error, got: " ++ show (cBad, eBad))

  putStrLn "x86-64 CLI compile and C object linking checks passed"

main :: IO ()
main = withScratch $ \dir -> do
  encodingAndElfTests dir
  env <- prepareLinkEnv dir
  fixtureTests env dir
  edgeCaseTests env dir
  gcAndRollbackTests env dir
  cliAndCLinkTests dir
