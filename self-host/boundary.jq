# Allowed direct edges within the package. Check every production component
# so an indirect dependency cannot bring the reference checker into the host.
{
  "exe:telomare": ["lib", "lib:portable"],
  "lib": ["lib:bootstrap", "lib:portable"],
  "lib:bootstrap": ["lib:seed"],
  "lib:seed": ["lib:portable"],
  "lib:portable": []
} as $allowed |
[.["install-plan"][] | select(.["pkg-name"] == "telomare")] as $units |
INDEX($units[]; .id) as $by_id |
# Parenthesized: before jq 1.8 `as` binds only the term on its left, so
# $missing became every component in the plan and the check always failed.
(($allowed | keys) - [$units[] | .["component-name"]]) as $missing |
if ($missing | length) > 0 then error("missing production components: \($missing)") else
  [$units[] |
   .["component-name"] as $from |
   select($allowed | has($from)) |
   (.depends + ."exe-depends")[] |
   $by_id[.]["component-name"] as $to |
   select($to and ($allowed[$from] | index($to) == null)) |
   "\($from) -> \($to)"] as $violations |
  if $violations == [] then "Production dependencies OK"
  else error("unexpected production dependencies: \($violations)") end
end
