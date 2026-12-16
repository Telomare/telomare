-- Shared runtime checks for the two persistence experiments.
module PersistenceHost (readStudy, compile, request, exercise) where
import Control.Monad (forM_, unless)
import qualified Core.Eval as Core
import Core.Value
import qualified Data.Map as Map
import Persistence
import Surface.Compile
import Surface.Syntax
import SyntaxStudy

readStudy :: String -> IO (FilePath,String)
readStudy name = do
  let file = "experiments/surface/" ++ name
  input <- readFile file
  pure (file,input)

compile :: Module -> Adapter -> IO (Val -> Val -> Val)
compile host adapter = do
  pre <- checked studyPrelude
  let modules = ("Host",host) : storage adapter
  program <- checked (compileLoaded (Loaded pre (Map.fromList modules) "Host"))
  let step = Core.evalWith True (cStep program)
  pure $ \s i -> step (pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i))

-- Independent reference for the host command format.
request :: [Val] -> Val
request fields = pairV (N (fromIntegral (length fields))) (listV fields)

exercise :: String -> ([Val] -> [Val]) -> (Val -> Val -> Val) -> (Val -> Val -> Val) -> IO ()
exercise label interpretation writer reader = do
  let ns = map N [0..3]
      edits = [[]] ++ [[x] | x <- ns] ++ [[x,y] | x <- ns, y <- ns]
      saves = [(fields,fstV (writer zeroV (request fields))) | fields <- edits]
  forM_ saves $ \(before,saved) ->
    forM_ edits $ \probe -> do
      let answer = sndV (reader saved (request probe))
          expected = if interpretation before == probe then N 1 else N 0
      unless (answer == expected) $
        fail (label ++ " wrong answer for " ++ show (before,probe) ++ " saved " ++ showVal saved)
  let invalid = [zeroV, pairV (N 9) zeroV, pairV (N 1) zeroV,
                 pairV (N 1) (listV [pairV (N 1) zeroV]),pairV (N 2) (listV [N 1])]
  forM_ invalid $ \bad -> do
    unless (reader bad (request []) == pairV (request []) (N 1)) $
      fail (label ++ " failed to recover from invalid state")
    unless (reader zeroV bad == pairV (request []) (N 1)) $
      fail (label ++ " failed to handle invalid command")
  putStrLn (label ++ " checked " ++ show (length edits ^ (2::Int)) ++ " two-step traces")
