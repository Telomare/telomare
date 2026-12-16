-- runghc -isrc -iexperiments/surface experiments/surface/Try.hs FILE [NAME [NAT...]]
import Control.Monad (forM)
import Core.Cost (Cost(..))
import Preview
import System.Environment (getArgs)
import System.Exit (die)
import System.IO.Error (catchIOError, ioeGetErrorString, isUserError)
import Text.Read (readMaybe)

main :: IO ()
main = do
  args <- getArgs
  case args of
    [] -> die "usage: Try.hs CLIENT.surface [NAME [NAT...]]"
    path:rest -> do
      preview <- catchIOError (loadPreview path) $ \err ->
        die (if isUserError err then ioeGetErrorString err else show err)
      case rest of
        [] -> mapM_ putStrLn (signatures preview)
        name:numbers -> do
          values <- forM numbers $ \s -> maybe (die ("expected a natural number, got " ++ s)) pure (readMaybe s)
          program <- either die pure (prepare preview name)
          (answer,actual,bound) <- either die pure (evaluate program values)
          let cost c = show (costTime c) ++ " time, " ++ show (costSpace c) ++ " space"
          putStrLn answer
          putStrLn ("Reference measured " ++ cost actual)
          putStrLn ("Reference bound    " ++ cost bound)
