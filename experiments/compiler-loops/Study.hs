-- Export the same Core plan and exact boundaries to both interpreters.
module Main where

import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Control.Monad
import Core.Content (termId)
import Core.Eval (evalWith)
import Core.Library (CodePlan, compilePlan, planId)
import Core.Selection (boundary)
import Core.Text (parseTerm)
import Core.Value
import CoreReply (decodeBuild)
import Data.Binary.Get (Get, getWord64le, runGet)
import qualified Data.Array as A
import qualified Data.Array.Unboxed as U
import qualified Data.ByteString.Lazy as B
import Data.ByteString.Builder (Builder, toLazyByteString, word8, word16LE, word32LE, word64LE)
import qualified Data.IntMap.Strict as I
import qualified Data.IntMap.Lazy as L
import Data.Char (ord)
import Data.Time.Clock
import SourceBundle
import Surface.Prelude (preludeSource)
import System.Environment
import System.FilePath
import System.IO

type Bodies = I.IntMap (G.Graph,[Int])

bodies :: CodePlan -> Bodies
bodies root = go I.empty [root]
  where
    go acc [] = acc
    go acc (p:ps)
      | I.member i acc = go acc ps
      | otherwise = let (g,refs) = G.shared p
                    in go (I.insert i (g,map planId refs) acc) (refs ++ ps)
      where i = planId p

ints :: [Int] -> Builder
ints = foldMap (word32LE . fromIntegral)

-- Same layout as nl_instr on little-endian hosts. Opcode 10 uses a
-- target table index and the root map for the loop continuation.
encode :: M.Jump -> Builder
encode j = case j of
  M.Halt r -> op 0 [r]
  M.SetZero r -> op 1 [r]
  M.GetLeft r a -> op 2 [r,a]
  M.GetRight d r a site -> op 3 [r,a,0,d,site]
  M.MakePair d r a b site -> op 4 [r,a,b,d,site]
  M.Compute d r p a site -> op (5+256*fromEnum p) [r,a,0,d,site]
  M.Test c yes -> op 6 [c,yes]
  M.Move r a end -> op 7 [r,a,end]
  M.Enter d n s param r end -> op 8 [d,n,s,param,r,end]
  M.Back d k z param r site body -> op 9 [d,k,z,param,r,body,site]
  where op k xs = ints (k:take 7 (xs ++ repeat 0))

tape :: Int -> (G.Graph,[Int]) -> IO Builder
tape i (g,refs) = do
  p <- either (fail . show) pure (M.prepare g)
  let flat@(M.Flat _ _ code) = M.flatten p
      l = M.layout p
      jumps = A.elems code
      emit [] js = foldMap encode js
      emit (h:hs) (M.Enter 0 n s _ r exit:M.Back 0 _ _ _ _ site _:js) =
        ints [10,h,n,s,r,site,exit,0] <> encode (M.Halt 0) <> emit hs js
      emit hs (j:js) = encode j <> emit hs js
      emit _ [] = error "missing call"
  unless (null refs || length [() | M.Enter{} <- jumps] == length refs) (fail "call count")
  pure $ ints [i,M.slots l,M.fuelSlots flat,length jumps,M.bitmapBytes l,M.indexBytes l]
      <> foldMap word8 (U.elems (M.table p))
      <> foldMap (foldMap word16LE . U.elems) (M.indices p)
      <> emit refs jumps

save :: FilePath -> Builder -> IO ()
save file = B.writeFile file . toLazyByteString

value :: Val -> Builder
value (N n) | n < 2^(63::Int) = word64LE (fromIntegral n)
value (P x y) = word64LE maxBound <> value x <> value y
value _ = error "fixture numeral exceeds binary format"

readValue :: Get Val
readValue = do
  k <- getWord64le
  if k == maxBound then pairV <$> readValue <*> readValue else pure (N (fromIntegral k))

requests :: IO [(String,Val)]
requests = do
  examples <- readSources "examples/surface"
  cases <- readSources "test/cases"
  let tiny = [("Test","step = snd\n")]
      single = pairV (N 1) . listV . map (N . fromIntegral . ord)
  pure [("empty",checkBundle "Test" tiny [("Prelude","")])
       ,("check",checkBundle "Test" tiny libraryFiles)
       ,("build",bundle "CheckedCounter" examples libraryFiles)
       ,("reject",checkBundle "bad_cyclic" cases libraryFiles)
       ,("lexer",single preludeSource)]

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  (mode:path:dir:names) <- getArgs
  start <- getCurrentTime
  let elapsed label = getCurrentTime >>= \t -> putStrLn (label ++ " " ++ show (diffUTCTime t start))
  term <- readFile path >>= either fail pure . parseTerm
  putStrLn (show (termId term))
  elapsed "read and identify"
  case mode of
    "self" -> do
      files <- readSources "self-host"
      save (dir </> "self") (value (boundary zeroV (bundle "BuildMain" files libraryFiles)))
    "verify" -> do
      result <- runGet readValue <$> B.readFile (dir </> "self.out")
      unless (not (isZero result) && isZero (fstV result)) (fail "compiler state")
      (step,clock) <- either fail pure (decodeBuild (sndV result))
      print (termId step,termId clock)
      unless (termId step == termId term) (fail "compiler changed during rebuild")
    "reference" -> do
      inputs <- requests
      let run = evalWith True term
      forM_ names $ \name -> do
        request <- maybe (fail name) pure (lookup name inputs)
        let x = boundary zeroV request
        save (dir </> name) (value x)
        let result = run x
            status = fstV (sndV result)
        unless (not (isZero result) && isZero (fstV result) &&
                status == N (if name == "reject" then 2 else 0))
          (fail ("unexpected reference result for " ++ name))
        save (dir </> name <.> "expected") (value result)
        elapsed name
    _ -> do
      let root = compilePlan True term
          (entry,fs) = case mode of
            "inline" -> (0,I.singleton 0 (G.lowerTerm term,[]))
            "shared" -> (planId root,bodies root)
            _ -> error "expected inline, shared or reference"
          size (g,_) = case G.counts g of
            n:_ -> n
            [] -> error "missing graph counts"
          sizes = I.map size fs
          expanded = L.mapWithKey (\i (_,hs) -> toInteger (sizes I.! i) + sum (map (expanded I.!) hs)) fs
      print (I.size fs,sum sizes,sum (map (length . snd) (I.elems fs)),expanded I.! entry)
      elapsed "lowered (bodies, SSA operations, calls, operations with copies)"
      let file = dir </> mode
      withBinaryFile file WriteMode $ \out -> do
        let write = B.hPut out . toLazyByteString
        write (ints [entry,I.size fs])
        forM_ (I.toList fs) $ \(i,f) -> tape i f >>= write
      elapsed "scheduled and serialized"
