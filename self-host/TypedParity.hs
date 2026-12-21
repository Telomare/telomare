-- Observe the installed CLI's typed cases at the point where it checked
-- each file. In particular a later sibling can shadow a library module.
module TypedParity (typedParity, compareStream) where

import Control.Monad (unless, when)
import Data.IORef
import System.Directory (createDirectory)
import System.FilePath (takeBaseName, takeDirectory, takeExtension)
import Core.Eval (evalWith)
import Core.Term (Term)
import Core.Value
import CoreReply (decodeBuild)
import SourceBundle
import StepChecks (boundary)
import Surface.Compile (compileFile, cStep)
import Typed (Expectation(..), typedTestsWith)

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
              Reject _ -> True
              _ -> not onlyRejections
            (label,request) = case expected of
              Stream _ _ -> ("stream",bundle)
              Accept -> ("accept",checkBundle)
              Reject _ -> ("reject",checkBundle)
        when (takeExtension file == ".surface" && selected) $ do
          putStrLn (label ++ " " ++ file)
          sources <- readSources (takeDirectory file)
          reply <- run (request name sources libraryFiles)
          verdict <- compareReply file expected reply
          case verdict of
            Left reason -> putStrLn ("  mismatch " ++ reason)
            Right _ -> pure ()
          modifyIORef' results ((name,label,verdict):)
  typedTestsWith observe dir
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
  Reject message -> case (fstV reply, map row (fromListV (sndV reply))) of
    (N 2,[(80,owner),(tag,_)]) | decodeText owner == takeBaseName file -> do
      putStrLn ("  diagnostic " ++ show tag ++ " for " ++ message)
      pure (Right 0)
    _ | accepted -> pure (Left ("accepted invalid source, expected " ++ message))
      | otherwise -> rejected
  Accept | accepted && isZero (sndV reply) -> pure (Right 0)
         | otherwise -> rejected
  Stream input output
    | not accepted -> rejected
    | otherwise -> do
      seed <- compileFile file
      pure $ do
        reference <- cStep <$> seed
        (program,_) <- decodeBuild reply
        compareStream reference program (lines input) (lines output)
  where
    accepted = not (isZero reply) && isZero (fstV reply)
    rejected = pure (Left (diagnostic reply))

compareStream :: Term -> Term -> [String] -> [String] -> Either String Int
compareStream seed program inputs outputs = replay zeroV inputs outputs
  where
    expected = evalWith True seed
    actual = evalWith True program
    replay state (raw:xs) (want:ys) = do
      x <- boundary state <$> parseVal raw
      let got = actual x
          ref = expected x
      unless (got == ref && showVal (sndV got) == want)
        (Left ("on " ++ raw ++ " got " ++ showVal got ++ ", seed " ++ showVal ref ++
               ", expected output " ++ want))
      replay (fstV got) xs ys
    replay _ [] [] = Right (length inputs)
    replay _ _ _ = Left "different numbers of inputs and outputs"
