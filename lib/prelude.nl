-- Predicates (item 9). A predicate is any one-argument function; a value
-- satisfies it when the result is nonzero.

Any _ = 1

Nat 0 = 1
Nat (0 : n) = Nat n
Nat _ = 0

data Bool = False | True

List p [] = 1
List p (x : xs) = p x && List p xs

-- Unicode scalar values (valid UTF-8 code points): 0..0xD7FF and 0xE000..0x10FFFF.
Char c = Nat c && c <= 1114111 && (c < 55296 || c > 57343)

Text xs = List Char xs

Pair p q (a, b) = p a && q b
Pair p q _ = 0

-- Booleans and arithmetic.

not x = x == 0

id x = x

const x _ = x

compose f g = \x -> f (g x)

min a b = if a < b then a else b

max a b = if a < b then b else a

mod a b requires b > 0
        ensures \r -> r < b
mod a b = a % b

div a b requires b > 0
div a b = a / b

-- Lists.

length [] = 0
length (_ : xs) = 1 + length xs

map f [] = []
map f (x : xs) = f x : map f xs

filter p [] = []
filter p (x : xs) = if p x then x : filter p xs else filter p xs

foldr f z [] = z
foldr f z (x : xs) = f x (foldr f z xs)

foldl f z [] = z
foldl f z (x : xs) = foldl f (f z x) xs

append [] ys = ys
append (x : xs) ys = x : append xs ys

reverse xs = foldl (\acc x -> x : acc) [] xs

sum xs = foldl (\a x -> a + x) 0 xs

-- Structural equality of arbitrary trees (2.4). The operator == compares
-- numerals; on other values it compares the lengths of their right spines.

same 0 0 = 1
same (a : b) (c : d) = same a c && same b d
same _ _ = 0

-- Quotients (9.7): x :: fixedBy n says x is a canonical form of n.

fixedBy t = \x -> same (t x) x
