-- | Shared definitions for native prediction and the portable report.
module Backend.Arena.Requirements (requirementsModel, Demand(..), Result(..)) where

import Numeric.Natural

-- | The identifier @arena-requirements-draft1@ for checked step reports. This model uses
-- different staging and bank allowances from the dispatch forecast.
requirementsModel :: String
requirementsModel = "arena-requirements-draft1"

-- | Requirements for one program and its exact state and input.
-- The report is independent of the session limits and prediction budget.
-- The capacities are sufficient bounds. Smaller arenas can sometimes
-- complete the same step with collection.
data Demand = Demand
  { work :: !Natural         -- ^ Dispatch work units, including allocation and arithmetic charges.
  , space :: !Natural        -- ^ Logical arena payload bytes, including fixed program arrays.
  , instructions :: !Natural -- ^ Dynamic flat instructions, including halt.
  , fresh :: !Natural        -- ^ Cumulative value-cell allocation allowance during dispatch.
  , capacity :: !Natural     -- ^ Sufficient value cells including inherited storage and staging.
  , width :: !Natural        -- ^ Sufficient 64-bit words per arithmetic bank.
  } deriving (Eq,Show)

-- Only comparison predictors can leave terminal storage unresolved.
data Result = Exact !Demand | NeedCore !Demand !Demand deriving (Eq,Show)
