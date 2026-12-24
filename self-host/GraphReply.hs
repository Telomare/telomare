{-# LANGUAGE OverloadedStrings #-}
-- The compiler emits ordered data and edges. Only this generic graph
-- operation needs to know the store's digest format.
module GraphReply (Definition(..), decodeGraph) where

import Control.Monad (unless)
import qualified Data.ByteString.Char8 as B
import Data.Char (chr)
import Data.Graph (flattenSCC, stronglyConnComp)
import Data.List (nub, sortOn)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Numeric.Natural (Natural)
import Runtime.Value
import SourceBundle (row)
import Store.Artifact (Digest, artifactKey)

data Definition = Definition
  { definitionName :: String
  , definitionId :: String
  , dependencies :: [(String,String)]
  } deriving (Eq, Show)

type Key = String
data Piece = Edge Key | Token [Natural]
type Body = [Piece]

edges :: Body -> [Key]
edges body = [key | Edge key <- body]

-- Root each recursive component at the requested member. Traverse ordered
-- occurrences to assign slots. Neither SCC order nor the names of the
-- members enter the encoding, even for symmetric cycles.
addresses :: M.Map Key Body -> M.Map Key Digest
addresses graph = foldl' add M.empty components
  where
    components = stronglyConnComp [(k,k,edges b) | (k,b) <- M.toList graph]
    add previous component =
      let members = S.fromList (flattenSCC component)
          discover _ [] = []
          discover seen (k:ks)
            | S.notMember k members || S.member k seen = discover seen ks
            | otherwise = k : discover (S.insert k seen) (edges (graph M.! k) ++ ks)
          address root =
            let order = discover S.empty [root]
                slots = M.fromList (zip order [0 :: Natural ..])
                encode (Token xs) = 0:xs
                encode (Edge key) = maybe [2] (\i -> [1,i]) (M.lookup key slots)
                bodies = map (graph M.!) order
                -- Each [2] consumes one digest, including repeated uses.
                -- Version 1 frames decimal naturals with list brackets and commas.
                external = [previous M.! k | b <- bodies, k <- edges b, S.notMember k members]
            in artifactKey ("definition/1/" <> B.pack (show (map (map encode) bodies))) external
      in M.union (M.fromSet address members) previous

decodeGraph :: Val -> Either String [Definition]
decodeGraph reply = do
  nodes <- parse (fromListV (sndV reply))
  let graph = M.fromList [(key,body) | (key,_,body) <- nodes]
      names = M.fromList [(key,if null name then key else name) | (key,name,_) <- nodes]
      hashes = addresses graph
      describe key = (names M.! key,show (hashes M.! key))
      result (key,_,body) = let (name,digest) = describe key
                            in Definition name digest (map describe (nub (edges body)))
  unless (M.size graph == length nodes && all (all (`M.member` graph) . edges) (M.elems graph))
    (Left "duplicate or dangling definition in graph")
  pure (sortOn definitionName (map result nodes))
  where
    text = traverse (\n -> if n <= 0x10ffff then Right (chr (fromIntegral n))
                           else Left "invalid graph name")
    parse [] = Right []
    parse (v:vs) | (123,payload) <- row v = do
      let count = spineLen (fstV v)
          (label,key) = splitAt (fromIntegral count) (map spineLen (fromListV payload))
          (body,rest) = break ((==123) . fst . row) vs
      unless (fromIntegral (length label) == count && not (null key || null body))
        (Left "invalid definition header")
      node <- (,,) <$> text key <*> text label <*> traverse (piece . row) body
      (node:) <$> parse rest
    parse _ = Left "expected definition header"
    piece (124,x) = Edge <$> text (map spineLen (fromListV x))
    piece (125,x) = Right (Token (map spineLen (fromListV x)))
    piece _ = Left "invalid definition token"
