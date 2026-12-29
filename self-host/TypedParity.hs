-- Observe the installed CLI's typed cases at the point where it checked
-- each file. In particular a later sibling can shadow a library module.
module TypedParity (typedParity, compareStream, traceNative) where

import Control.Monad (unless, when)
import Data.IORef
import System.Directory (createDirectory)
import System.FilePath (takeBaseName, takeDirectory, takeExtension)
import Runtime.Value
import Backend.X86 (linkObjects, withTempDir)
import Backend.X86.Toolchain (compileC)
import Backend.X86.ELF (buildElfModule)
import qualified Data.ByteString as BS
import Data.List (isInfixOf)
import Data.List.NonEmpty (NonEmpty(..))
import NativeReply (decodeNative)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import System.Process (readProcessWithExitCode)
import SourceBundle
import Surface.Compile (Compiled, compileFile, checkFile, cIR)
import Surface.Interp (interp)
import Typed (Expectation(..), typedCases)

typedParity :: (Val -> IO Val) -> FilePath -> [String] -> IO ()
typedParity run dir options = do
  createDirectory dir
  results <- newIORef []
  let (onlyRejections,names) = case options of
        "--rejects":rest -> (True,rest)
        _ -> (False,options)
      observe file expected = do
        let name = takeBaseName file
            selected = (null names || name `elem` names) && case expected of
              Reject _ _ -> True
              _ -> not onlyRejections
            (label,request) = case expected of
              Stream _ _ -> ("stream",nativeBundle)
              Accept -> ("accept",checkBundle)
              Reject _ _ -> ("reject",checkBundle)
        when (takeExtension file == ".tel" && selected) $ do
          putStrLn (label ++ " " ++ file)
          case expected of
            Reject _ message -> do
              result <- checkFile file
              case result of
                Left err | message `isInfixOf` err -> pure ()
                _ -> fail ("seed expected " ++ message ++ ", got " ++ show result)
            Accept -> checkFile file >>= either fail (const (pure ()))
            Stream _ _ -> pure ()
          sources <- readSources (takeDirectory file)
          reply <- run (request name sources libraryFiles)
          verdict <- compareReply file expected reply
          case verdict of
            Left reason -> putStrLn ("  mismatch " ++ reason)
            Right _ -> pure ()
          modifyIORef' results ((name,label,verdict):)
  typedCases observe dir
  rows <- readIORef results
  let missing = filter (\n -> notElem n [name | (name,_,_) <- rows]) names
      matched = [n | (_,_,Right n) <- rows]
      report label = case [r | (_,k,r) <- rows, k == label] of
        [] -> pure ()
        rs -> putStrLn (label ++ " matched " ++ show (length [() | Right _ <- rs]) ++ " of " ++ show (length rs))
  mapM_ report ["reject","accept","stream"]
  putStrLn ("Matched " ++ show (length matched) ++ " of " ++ show (length rows) ++
            " typed cases, including " ++ show (sum matched) ++ " stream steps")
  unless (null missing) (fail ("unknown typed cases " ++ show missing))
  unless (length matched == length rows) (fail "typed CLI mismatches")

-- The seed already checked the requested error text. Track whether the
-- other compiler rejects the same source independently of wording. An
-- unsupported form or an exhausted resource is never a source rejection.
compareReply :: FilePath -> Expectation -> Val -> IO (Either String Int)
compareReply file expected reply = case expected of
  Reject expectedTag message -> case (fstV reply, map row (fromListV (sndV reply))) of
    (N 2,[(80,owner),(tag,_)]) | decodeText owner == takeBaseName file && tag == expectedTag -> do
      putStrLn ("  diagnostic " ++ show tag ++ " for " ++ message)
      pure (Right 0)
    _ | accepted -> pure (Left ("accepted invalid source, expected " ++ message))
      | otherwise -> rejected
  Accept | accepted && isZero (sndV reply) -> pure (Right 0)
         | otherwise -> rejected
  Stream input output
    | not accepted -> rejected
    | otherwise -> do
      seed <- compileFile file >>= either fail pure
      let xs = lines input; ys = lines output
      if length xs == length ys then compareStream seed reply (zip xs ys)
        else pure (Left "different numbers of inputs and outputs")
  where
    accepted = not (isZero reply) && isZero (fstV reply)
    rejected = pure (Left (diagnostic reply))

-- The driver includes the arena source to reach its internals.
traceObject :: BS.ByteString
traceObject = unsafePerformIO (compileC [] "self-host/TraceNative.c")
{-# NOINLINE traceObject #-}

-- Compare every committed successor as well as the visible output.
traceNative :: Val -> Val -> [String] -> IO [Val]
traceNative reply initial inputs = withTempDir $ \dir -> do
  entry :| bodies <- either fail pure (decodeNative "nl_main" reply)
  let exe = dir </> "trace"
  linkObjects [] exe [buildElfModule entry bodies,traceObject] >>= either fail pure
  (status,out,err) <- readProcessWithExitCode exe (showVal initial:inputs) ""
  unless (status == ExitSuccess && null err) (fail (show (status,err)))
  let pairs (o:s:rest) = (pairV s o :) <$> pairs rest
      pairs [] = Right []
      pairs _ = Left "incomplete native trace"
  either fail pure (traverse parseVal (lines out) >>= pairs)

compareStream :: Compiled -> Val -> [(String,String)] -> IO (Either String Int)
compareStream seed reply steps = do
  trace <- traceNative reply zeroV (map fst steps)
  pure (replay zeroV steps trace)
  where
    replay state ((raw,want):xs) (got:rest) = do
      x <- boundary state <$> parseVal raw
      ref <- interp (cIR seed) x
      unless (got == ref && showVal (sndV got) == want)
        (Left ("on " ++ raw ++ " got " ++ showVal got ++ ", seed " ++ showVal ref ++
               ", expected output " ++ want))
      replay (fstV got) xs rest
    replay _ [] [] = Right (length steps)
    replay _ _ _ = Left "unexpected native trace length"
