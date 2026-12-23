-- Check kernel syntax, including inputs outside the typed surface language.
module ProverProbe (probe) where

import qualified Data.Map as M
import Surface.Elab (elaborate)
import Surface.IR (Program)
import qualified Surface.ProofCache as Proof
import Surface.Syntax (Module)

probe :: Module -> String -> Module -> Either String Program
probe pre name m = do
  (ir,_) <- elaborate pre (M.singleton name m) name
  Proof.verifiedIR <$> Proof.checkProgram Proof.verify "step" ir
