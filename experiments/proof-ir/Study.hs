module Main (main) where

import Control.Monad (forM,forM_,unless)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.Maybe (isNothing)
import System.Environment (getArgs)
import System.IO (BufferMode(..),hSetBuffering,stdout)
import Text.Printf (printf)
import Surface.Compile (loadProgram,Loaded(..))
import Surface.Elab (elaborate)
import Surface.IR
import qualified Surface.Prove as Seed
import qualified AtomVariant
import Logic
import Search
import Extract
import Certificate
import Checks (checks)
import Assess (assess,bench)

study :: FilePath -> Program -> IO (Bool,Bool)
study path p = do
  let (failures,linear) = Seed.prove p
      seed = null failures
      (af,al) = AtomVariant.prove p
      (lemmas,pre) = discover p
      (gs,optional) = obligations pre (IM.map fst lemmas) p
      attempt (Goal _ _ fs) = search 128 fs
      answers = map attempt gs
      closed = [(fs,q) | (Goal _ _ fs,Just q) <- zip gs answers]
      without = length (filter (isNothing . attempt) (extract IM.empty p))
      immediate = length [() | Goal _ _ [Any []] <- gs]
      decreases = length [() | Goal _ ob _ <- gs, obWhat ob == "decrease"]
      total = sum [steps q | (_,q) <- closed]
      n = length gs
  unless (seed == null af && (not seed || linear == al)) $
    putStrLn ("  atom difference " ++ path)
  unless (checkLemmas p lemmas && all (uncurry replay) closed) $
    fail ("invalid proof in " ++ path)
  ok <- case sequence answers of
    Nothing -> pure False
    Just proofs -> do
      let cert = Certificate lemmas pre proofs (IM.mapMaybe (search 128) optional)
      case verify p cert of
        Nothing -> fail ("incomplete certificate in " ++ path)
        Just lin -> unless (lin == linear) $
          putStrLn ("  linear difference " ++ path ++ " " ++ show (IS.size lin,IS.size linear))
      pure True
  forM_ (zip gs answers) $ \(Goal _ ob _,q) ->
    case q of
      Nothing -> putStrLn ("  open " ++ show (obPos ob) ++ " " ++ obWhat ob)
      Just _ -> pure ()
  printf "%s seed=%s goals=%d immediate=%d decreases=%d openWithout=%d lemmas=%d open=%d steps=%d\n"
    path (show seed) n immediate decreases without (IM.size lemmas) (n - length closed) total
  pure (seed,ok)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  case args of
    ["--assess"] -> assess
    "--bench":files -> bench files
    files -> checks >> compareFiles files

compareFiles :: [FilePath] -> IO ()
compareFiles files = do
  results <- forM files $ \path -> do
    loaded <- loadProgram path
    case loaded >>= \l -> fst <$> elaborate (ldPrelude l) (ldModules l) (ldMain l) of
      Left e -> do
        putStrLn ("skip " ++ path ++ " " ++ takeWhile (/= '\n') e)
        pure Nothing
      Right p -> Just <$> study path p
  let count s t = length (filter (== Just (s,t)) results)
  printf "both=%d seedOnly=%d trialOnly=%d neither=%d skipped=%d\n"
    (count True True) (count True False) (count False True) (count False False)
    (length (filter isNothing results))
