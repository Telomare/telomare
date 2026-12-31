-- | Surface syntax. See surface-language.md for concrete examples and
-- spec.txt, Part II for the static rules.
module Surface.Syntax (module Surface.Syntax, module Runtime.Location) where

import Runtime.Location

import Numeric.Natural (Natural)

data Expr
  = EVar Pos String
  | ENat Natural
  | EApp Expr Expr
  | ELam Pos [Pat] Expr
  | ELet Pos [Def] Expr
  | EIf Pos Expr Expr Expr
  | ECase Pos Expr [(Pat, Expr)]
  | EPair Expr Expr
  | EAnn Pos Expr Expr            -- ^ Refinement obligation (spec 9.1).
  deriving Show

data Pat
  = PVar Pos String
  | PWild
  | PNat Natural
  | PPair Pat Pat
  | PCon Pos String [Pat]
  | PCheckedNat Natural  -- ^ a literal of type Nat, not an encoding
  deriving Show

data Clause = Clause { clPos :: Pos, clPats :: [Pat], clBody :: Expr }
  deriving Show

-- | A contract header (9.2, 11.3):
-- @name params [requires e] [ensures e] [decreasing e]@.
data Header = Header
  { hdPos :: Pos
  , hdParams :: [Pat]
  , hdRequires :: Maybe Expr
  , hdEnsures :: Maybe Expr
  , hdDecreasing :: Maybe Expr
  } deriving Show

-- | One named definition of a store: its clauses and any contract.
data Def = Def
  { defName :: String
  , defPos :: Pos
  , defClauses :: [Clause]
  , defHeader :: Maybe Header
  , defSig :: Maybe [Expr]          -- ^ @f :: A -> B@: predicates, result last
  } deriving Show

defArity :: Def -> Int
defArity d = case defClauses d of
  c : _ -> length (clPats c)
  [] -> 0

data DataDecl = DataDecl { ddPos :: Pos, ddName :: String, ddCons :: [(String, [Expr])] }
  deriving Show

data Module = Module
  { modImports :: [(Pos, String)]
  , modData :: [DataDecl]
  , modDefs :: [Def]
  } deriving Show
