-- Live physical root maps for scheduled SSA blocks.
module Backend.Arena.Roots (programWith, CodeBlock(..), Action(..)) where

import qualified Data.IntSet as S
import Backend.Arena.Graph

type Slot = Int
type Roots = S.IntSet
data CodeBlock a = CodeBlock [(Slot, Action)] a
data Action = Do !Op !Roots | If !Slot !(CodeBlock Slot) !(CodeBlock Slot)
            | Repeat !Slot !Slot !Slot Roots !(CodeBlock (Slot, Slot))

-- Walk physical locations backwards after layout. Each builder accepts
-- the slots reserved by enclosing continuations. The free set excludes
-- those reservations so that an outer loop can compute its captures once.
maps :: (Op -> Bool) -> (a -> [Slot]) -> Block a -> (Roots, Roots -> CodeBlock a)
maps safe outputs (Block ops out) = foldr plan (S.fromList (outputs out), const (CodeBlock [] out)) ops
  where
    plan (dst, i) (after, rest) = (before, build)
      where
        through = S.delete dst after
        (needed, emit) = case i of
          Simple op -> (S.fromList (uses op), \outer -> Do op (if safe op then S.union outer before else S.empty))
          Choose c l h ->
            let (a, yes) = maps safe (:[]) l
                (b, no) = maps safe (:[]) h
            in (S.insert c (S.union a b), \outer ->
                  let keep = S.union through outer in If c (yes keep) (no keep))
          Loop n s arg body ->
            let (inputs, inside) = maps safe (\(k, z) -> [k, z]) body
                pinned = S.delete arg inputs
            in (S.insert n (S.insert s pinned), \outer ->
                 let keep = S.unions [pinned, through, outer] in Repeat n s arg keep (inside keep))
        before = S.union through needed
        build outer =
          let CodeBlock more result = rest outer
          in CodeBlock ((dst, emit outer) : more) result

programWith :: (Op -> Bool) -> Graph -> CodeBlock Slot
programWith safe g = snd (maps safe (:[]) g) S.empty
