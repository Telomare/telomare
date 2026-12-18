-- Read a single source file on stdin and print the generated Core.
module Main (main) where

import System.Environment (getArgs)
import System.Exit (die)
import Core.Eval (evalWith)
import Core.Text (printTerm)
import Core.Value
import CoreReply (decodeDigits, decodeStep)
import StepChecks (boundary, loadStep, request)
import Surface.Compile (cStep)

main :: IO ()
main = do
  args <- getArgs
  (path,decode,render) <- case args of
    [] -> pure ("self-host/CoreMain.surface",decodeStep,printTerm "step")
    ["--digits"] -> pure ("self-host/ReportMain.surface",decodeDigits,
                          ("-- newlang-cost 1 digits standard\n" ++) . printTerm "cost")
    _ -> die "usage: Bootstrap.hs [--digits]"
  compiler <- loadStep path
  src <- getContents
  let result = evalWith True (cStep compiler) (boundary zeroV (request src))
  if isZero result || not (isZero (fstV result))
    then die "invalid compiler state"
    else either die (putStr . render) (decode (sndV result))
