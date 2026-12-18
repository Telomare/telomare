# Adapt the elaborator at a27a7b3 to today's typed syntax and call IR.
# Keep the historical analysis limited to a single path per argument.
/^headPat env p = case p of$/a\  PCheckedNat n -> headPat env (PNat n)
/^eval env e args = case e of$/a\  EUnreachable -> eval env (ENat 0) args
s/(map snd leaves) Nothing/(map ((>>= callOrigin . pure) . snd) leaves) Nothing/
