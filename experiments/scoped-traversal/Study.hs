-- Run the same parsed definitions through the Haskell resolver, newlang
-- IR and Core. Intern names per definition without consulting the oracle.
module Main where

import Control.Exception (evaluate)
import Control.Monad (forM, forM_, unless, when)
import Control.Monad.State.Strict (State, get, put, runState)
import qualified Data.IntSet as IS
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import Data.Maybe (catMaybes, maybeToList)
import qualified Data.Set as S
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)
import System.FilePath (takeBaseName)
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)
import Core.Cost
import Core.Eval (evalWith)
import Core.Term (termSize)
import Core.Value
import Surface.Compile
import Surface.Interp (interp)
import Surface.Parser (parseTyped, typedBody)
import qualified Surface.ProofCache as Proof
import Surface.Resolve (fvDef, fvTypedDef)
import Surface.Syntax

type Encode = State (M.Map String Val) Val

name :: String -> Encode
name x = do
  table <- get
  let v = M.findWithDefault (N (fromIntegral (M.size table + 1))) x table
  put (M.insert x v table)
  pure v

many :: (a -> Encode) -> [a] -> Encode
many f = fmap listV . mapM f

pair :: Encode -> Encode -> Encode
pair = liftA2 pairV

pat :: Pat -> Encode
pat p = case p of
  PVar _ x -> pair (pure (N 0)) (name x)
  PNat _ -> pure (pairV (N 1) zeroV)
  PCheckedNat _ -> pure (pairV (N 1) zeroV)
  PPair a b -> pair (pure (N 2)) (pair (pat a) (pat b))
  PCon _ _ ps -> pair (pure (N 3)) (many pat ps)
  PWild -> pure zeroV

expr :: Expr -> Encode
expr e = case e of
  EVar _ x -> node 0 (name x) (pure zeroV)
  ENat _ -> pure zeroV
  EUnreachable -> pure zeroV  -- coverage fallback has no free names
  EApp a b -> node 2 (expr a) (expr b)
  ELam _ ps b -> node 3 (many pat ps) (expr b)
  ELet _ ds b -> node 4 (many def ds) (expr b)
  EIf _ a b c -> node 5 (expr a) (pair (expr b) (expr c))
  ECase _ a bs -> node 6 (expr a) (many (\(p,b) -> pair (pat p) (expr b)) bs)
  EPair a b -> node 7 (expr a) (expr b)
  EAnn _ a b -> node 8 (expr a) (expr b)
  where node tag a b = pair (pure (N tag)) (pair a b)

def :: Def -> Encode
def d = pair (name (defName d)) (pair (many clause (defClauses d))
          (pair (many header (maybeToList (defHeader d))) (many expr (maybe [] id (defSig d)))))
  where
    clause c = pair (many pat (clPats c)) (expr (clBody c))
    header h = pair (many pat (hdParams h))
      (many expr (catMaybes [hdRequires h,hdEnsures h,hdDecreasing h]))

fixture :: String -> FilePath
fixture label = "experiments/scoped-traversal/" ++ label ++ ".surface"

build :: FilePath -> IO Compiled
build file = do
  c <- compileFile file >>= either fail pure
  putStrLn (takeBaseName file ++ " Core nodes " ++ show (termSize (cStep c)))
  -- Recheck just the specialized entry, excluding parsing, specialization,
  -- library checking and lowering. No store or persistent proof cache.
  start <- getCPUTime
  checked <- either fail pure (Proof.checkProgram Proof.verify "step" (cIR c))
  _ <- evaluate (IS.size (Proof.linearInstances checked))
  end <- getCPUTime
  putStrLn ("  entry proof CPU microseconds " ++ show ((end-start) `div` 1000000))
  pure c

declines :: FilePath -> IO ()
declines file = do
  result <- compileFile file
  case result of
    Left msg | "no argument gets structurally smaller" `isInfixOf` msg ->
      putStrLn (takeBaseName file ++ " failed structural descent as expected")
    Left msg -> fail msg
    Right _ -> fail ("unexpected acceptance of " ++ file)

-- Exercise the phase-specific oracles. On parsed definitions we also
-- compare the two modes on the same inputs, even when a signature is
-- still a type. On linked definitions use the compiler's actual fvDef.
main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  (work:files) <- getArgs
  let variants = [(label,work ++ "/" ++ label ++ "/" ++ label ++ ".surface")
                 | label <- ["Partial","Concat"]]
  declines (fixture "Fused")
  extra <- mapM (traverse build) variants
  fixed <- build (fixture "Fixed")
  direct <- build (fixture "Direct")
  raw <- build (fixture "RawWalk")
  decode <- build (fixture "Decode")
  fixedBoth <- build (fixture "FixedBoth")
  rawBoth <- build (fixture "RawBoth")
  unless (cStep fixed == cStep direct) (fail "walkWith changed Core")
  putStrLn "Fixed and Direct have identical Core"
  let programs = [(label,cIR c,evalWith True (cStep c))
                 | (label,c) <- [("Fixed",fixed),("Direct",direct),("RawWalk",raw)] ++ extra]
      run label d mode oracle = do
        let (wire,table) = runState (def d) M.empty
            input = pairV (N mode) wire
            state = pairV (N 2) (N 1)
            x = pairV (pairV (N (nodeCount state)) (N (nodeCount input))) (pairV state input)
            want = S.map (table M.!) (oracle d)
            matches expected out = let ids = fromListV out
                                   in length ids == S.size expected && S.fromList ids == expected
            check v = fstV v == state && matches want (sndV v)
            checkBoth v = fstV v == state && matches want (fstV (sndV v))
                          && matches (S.map (table M.!) (fvDef d)) (sndV (sndV v))
        forM_ programs $ \(program,ir,core) -> do
          actual <- either fail pure (interp ir x)
          unless (check actual && actual == core x)
            (fail (show (label,mode,program,table,want,actual,core x)))
        when (mode == 0 && label `elem` samples) $ do
          let costs verify c = do
                let (v,Cost t s) = measure Digits (cStep c) x
                unless (verify v && interp (cIR c) x == Right v) (fail ("cost run " ++ label))
                pure [show t, show s]
          codec <- costs ((== state) . fstV) decode
          one <- mapM (costs check) [fixed,raw]
          both <- mapM (costs checkBoth) [fixedBoth,rawBoth]
          putStrLn (unwords ([label,show (nodeCount input)] ++ codec ++ concat (one ++ both)))
  putStrLn "definition nodes decode-time decode-peak fix-time fix-peak raw-time raw-peak fix2-time fix2-peak raw2-time raw2-peak"
  counts <- forM files $ \file -> do
    parsed <- readFile file >>= either fail pure . parseTyped file
    let ds = modDefs (typedBody parsed)
    forM_ ds $ \d -> do
      let test = run (takeBaseName file ++ "." ++ defName d) d
      test 0 fvTypedDef
      test 1 fvDef
    pure (length ds,length [() | d <- ds, fvDef d /= fvTypedDef d])
  putStrLn (show (sum (map fst counts)) ++ " parsed definitions in " ++ show (length files) ++
            " files, modes differ on " ++ show (sum (map snd counts)))
  loaded <- loadProgram "examples/surface/TreeFolds.surface" >>= either fail pure
  let linked = concatMap modDefs (ldPrelude loaded : M.elems (ldModules loaded))
  forM_ linked $ \d -> run (defName d) d 1 fvDef
  putStrLn (show (length linked) ++ " linked definitions including the prelude")
  where
    samples = ["Cases.shadow","Cases.group","Cases.branch","Recursion.cata","Scope.visit","Fixed.step"]
