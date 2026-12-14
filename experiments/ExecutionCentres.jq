# Credit self ticks and bytes once, under the nearest named operation.
# Keep host construction separate from allocation by the flat tape.
def phase($old; $m; $f):
  if $m == "ArenaHost" then "io"
  elif $m == "Backend.Arena.Session" and $f == "advance" then "session"
  elif $m == "Backend.Arena.Session" and $f == "countNodes" then "count"
  elif $m == "Backend.Arena.Boundary" and $f == "parseWith" then "parse"
  elif $m == "Backend.Arena.Boundary" and $f == "writeValue" then "format"
  elif $m == "Backend.Arena.Machine" then
    if $f == "dispatchWithin" then "dispatch"
    elif $f == "collect" then "collect"
    elif $f == "clearMarks" then "clear"
    elif $f == "primitive" then "arithmetic"
    elif $f == "allocate" and ($old == "dispatch" or $old == "arithmetic") then "allocate"
    else $old end
  else $old end;
(.cost_centres | map({key:(.id|tostring),value:.}) | from_entries) as $c |
def visit($old):
  $c[.id|tostring] as $cc |
  phase($old; $cc.module; $cc.label) as $p |
  (if .ticks + .alloc > 0 then {phase:$p,ticks,alloc} else empty end),
  (.children[] | visit($p));
[.profile | visit("other")] | group_by(.phase) |
map({phase:.[0].phase,ticks:(map(.ticks)|add),bytes:(map(.alloc)|add)}) |
(map(select(.phase != "other").ticks) | add) as $total |
.[] | [$case,$records,.phase,.ticks,.bytes,(if .phase == "other" then null else ((10000*.ticks/$total|round)/100) end)] | @csv
