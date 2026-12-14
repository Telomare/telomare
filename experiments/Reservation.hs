-- Pure host-side pricing for the trusted arena-requirements-draft1 report.
module Reservation (Demand(..), Profile(..), Price(..), readDemand, include, price, parserAllowance) where

import Backend.Arena.Requirements (Demand(..))

import ArenaReport
import Core.Value
import Data.Char (isDigit)
import Data.List (genericLength)
import Numeric.Natural

data Profile = Profile
  { cells, bankWords, parserSlots :: !Natural } deriving (Eq,Show)

data Price = Price
  { reserved, temporary, total, hostGC :: !Natural } deriving (Eq,Show)

readDemand :: Val -> Either String Demand
readDemand v = do
  fields' <- decodeFor Requirements Resources v
  case map snd fields' of
    [t,s,i,a,k,w] -> Right (Demand t s i a k w)
    _ -> Left "expected requirements resources layout"

-- For a known sequence start at (0,1,0), then take independent maxima.
-- Parser demand is supplied by the adapter for the specific spelling.
include :: Profile -> (Demand,Natural) -> Profile
include (Profile c w p) (d,slots) =
  Profile (max c (capacity d)) (max w (width d)) (max p slots)

-- Nothing means unknown history. A supplied high address must be a
-- certified upper bound after the preceding commit or rollback.
price :: Profile -> Maybe Natural -> Natural -> Demand -> Either String Price
price (Profile c w p) high slots d
  | c < capacity d = Left "insufficient cells for cumulative guarantee"
  | w < width d = Left "insufficient bank width"
  | p < slots = Left "insufficient parser allowance"
  | h > c = Left "invalid inherited address"
  | otherwise = Right (Price base tmp (base+tmp) (8+11*r))
  where
    h = maybe c id high
    r = max h (capacity d)
    base = space d + 25*(c-capacity d) + 32*(w-width d) + 9*p
    tmp = 24*r+20*w

-- Valid records only. Each opener and each decimal token can push once.
-- Closing a group replaces at least its opener. With quoted text use
-- the simpler character bound, which also covers escapes and digits.
parserAllowance :: String -> Natural
parserAllowance raw
  | '"' `elem` raw = genericLength raw
  | otherwise = count 0 raw
  where
    count !k [] = k
    count !k (x:xs)
      | isDigit x = count (k+1) (dropWhile isDigit xs)
      | x == '(' || x == '[' = count (k+1) xs
      | otherwise = count k xs
