-- Probe the prover on kernel syntax, including inputs outside the typed
-- surface language. The comparison scripts rebuild verification with
-- each variant of Surface.Prove.
module ProverProbe (probe) where

import qualified Data.Map as M
import Core.Term (Term)
import Surface.Elab (elaborate)
import Surface.IR (Program)
import Surface.Lower (verifyProgram, eraseVerified, planFuel, lower, loweredStep)
import Surface.Syntax (Module)

probe :: Module -> String -> Module -> Either String (Program, Term)
probe pre name m = do
  (ir,_) <- elaborate pre (M.singleton name m) name
  checked <- verifyProgram ir
  result <- planFuel (eraseVerified checked) >>= lower
  pure (ir,loweredStep result)
