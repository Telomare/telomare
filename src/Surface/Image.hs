module Surface.Image (Compiled, fromVerified, cIR, cErased, cWarnings,
                      snapshot, runImage, prepare) where

import Runtime.Image (Image, resolve, evaluate, executable, runImage)
import qualified Runtime.Image as Image
import qualified Data.ByteString as B
import Runtime.Value
import qualified Surface.ProofCache as Proof
import Surface.IR

data Compiled = Compiled Program [String] Image (Val -> Val)

cIR :: Compiled -> Program
cIR (Compiled program _ _ _) = program

cWarnings :: Compiled -> [String]
cWarnings (Compiled _ warnings _ _) = warnings

prepare :: Compiled -> Val -> Val
prepare (Compiled _ _ _ step) = step

fromVerified :: Proof.VerifiedProgram -> [String] -> Compiled
fromVerified checked warnings = Compiled prog warnings code (evaluate code)
  where
    prog = Proof.verifiedIR checked
    code = resolve (executable prog)

cErased :: Compiled -> Program
cErased = executable . cIR

snapshot :: Compiled -> B.ByteString
snapshot (Compiled _ _ image _) = Image.snapshot image
