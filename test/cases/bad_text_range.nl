-- expect-error: must satisfy its annotation
-- Code point 0x110000 (1114112) exceeds Unicode maximum 0x10FFFF.
step (_, (s, _)) = (s, (1114112 :: Char))
