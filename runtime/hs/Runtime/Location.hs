{-# LANGUAGE DeriveAnyClass #-}
module Runtime.Location (Pos(..), noPos) where

import Data.Binary (Binary)
import GHC.Generics (Generic)

data Pos = Pos { posFile :: String, posLine :: !Int, posCol :: !Int }
  deriving (Eq, Ord, Generic, Binary)

instance Show Pos where
  show (Pos f l c) = f ++ ":" ++ show l ++ ":" ++ show c

noPos :: Pos
noPos = Pos "<builtin>" 0 0
