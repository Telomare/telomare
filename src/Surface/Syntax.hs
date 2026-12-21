{-# LANGUAGE DeriveAnyClass, PatternSynonyms #-}
-- | Surface syntax. See surface-language.md for concrete examples and
-- spec.txt, Part II for the static rules.
module Surface.Syntax where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import Numeric.Natural (Natural)

data Pos = Pos { posFile :: String, posLine :: !Int, posCol :: !Int }
  deriving (Eq, Ord, Generic, Binary)

instance Show Pos where
  show (Pos f l c) = f ++ ":" ++ show l ++ ":" ++ show c

noPos :: Pos
noPos = Pos "<builtin>" 0 0

-- Only typed coverage can exclude a failed match after erasure.
data LambdaMatch = NeedsProof | Exhaustive
  deriving (Show,Generic,Binary)

data Expr
  = EVar Pos String
  | ENat Natural
  | EApp Expr Expr
  | ELambda Pos LambdaMatch [Pat] Expr
  | ELet Pos [Def] Expr
  | EIf Pos Expr Expr Expr
  | ECase Pos Expr [(Pat, Expr)]
  | EPair Expr Expr
  | EAnn Pos Expr Expr            -- ^ Refinement obligation (spec 9.1).
  | EUnreachable                 -- ^ A typed match excludes this encoding.
  deriving (Show,Generic,Binary)

-- Source and synthetic lambdas start without coverage evidence.
pattern ELam :: Pos -> [Pat] -> Expr -> Expr
pattern ELam p ps b <- ELambda p _ ps b
  where ELam p ps b = ELambda p NeedsProof ps b
{-# COMPLETE EVar, ENat, EApp, ELam, ELet, EIf, ECase, EPair, EAnn, EUnreachable #-}

data Pat
  = PVar Pos String
  | PWild
  | PNat Natural
  | PPair Pat Pat
  | PCon Pos String [Pat]
  | PCheckedNat Natural  -- ^ After type checking a literal against Nat.
  deriving (Show,Generic,Binary)

data Clause = Clause { clPos :: Pos, clPats :: [Pat], clBody :: Expr }
  deriving (Show,Generic,Binary)

-- | A contract header (9.2, 11.3):
-- @name params [requires e] [ensures e] [decreasing e]@.
data Header = Header
  { hdPos :: Pos
  , hdParams :: [Pat]
  , hdRequires :: Maybe Expr
  , hdEnsures :: Maybe Expr
  , hdDecreasing :: Maybe Expr
  } deriving (Show,Generic,Binary)

-- | One named definition of a store: its clauses and any contract.
data Def = Definition
  { defName :: String
  , defPos :: Pos
  , defClauses :: [Clause]
  , defHeader :: Maybe Header
  , defSig :: Maybe [Expr]          -- ^ @f :: A -> B@: predicates, result last
  , defRankArgs :: [Int]           -- ^ Natural arguments eligible for inferred descent after type erasure.
  } deriving (Show,Generic,Binary)

pattern Def :: String -> Pos -> [Clause] -> Maybe Header -> Maybe [Expr] -> Def
pattern Def n p cs h sig <- Definition n p cs h sig _
  where Def n p cs h sig = Definition n p cs h sig []
{-# COMPLETE Def #-}

defArity :: Def -> Int
defArity d = case defClauses d of
  c : _ -> length (clPats c)
  [] -> 0

data DataDecl = DataDecl { ddPos :: Pos, ddName :: String, ddCons :: [(String, [Expr])] }
  deriving (Show,Generic,Binary)

data Module = Module
  { modImports :: [(Pos, String)]
  , modData :: [DataDecl]
  , modDefs :: [Def]
  } deriving (Show,Generic,Binary)
