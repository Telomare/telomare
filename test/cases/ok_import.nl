-- input: 4
-- output: 18
-- Modules are stores; an import brings a module's definitions into scope
-- (13.5).
import Util

step (_, (s, i)) = let j = double i in (s, j + limit)
