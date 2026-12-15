-- expect-error: must satisfy its annotation
-- UTF-16 surrogate 0xD800 (55296) is not a valid UTF-8 code point.
step (_, (s, _)) = (s, ([65, 55296] :: Text))
