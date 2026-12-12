{-# LANGUAGE TemplateHaskell #-}
-- | The prelude, written in the surface language (lib/prelude.nl) and
-- embedded at compile time.
module Surface.Prelude (preludeSource) where

import Language.Haskell.TH (runIO, stringE)
import Language.Haskell.TH.Syntax (addDependentFile)

preludeSource :: String
preludeSource = $(addDependentFile "lib/prelude.nl" >> runIO (readFile "lib/prelude.nl") >>= stringE)
