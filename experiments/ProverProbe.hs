-- Probe the prover on kernel syntax, including inputs outside the typed
-- surface language. The comparison scripts substitute Surface.Prove here.
module ProverProbe (probe) where

import Control.Monad (unless)
import qualified Data.Map as M
import Core.Term (Term)
import Surface.Elab (elaborate)
import Surface.IR (Program, eraseProgram)
import Surface.Lower (checkMeasureDependencies, checkTermination, lower)
import Surface.Prove (prove)
import Surface.Syntax (Module)

probe :: Module -> String -> Module -> Either String (Program, Term)
probe pre name m = do
  (ir,_) <- elaborate pre (M.singleton name m) name
  checkMeasureDependencies ir
  let (failures,linear) = prove ir
  unless (null failures) (Left (unlines (map show failures)))
  checkTermination linear ir
  (step,_,_) <- lower linear (eraseProgram ir)
  pure (ir,step)
