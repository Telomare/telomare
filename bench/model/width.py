"""Upper bounds on the treewidth of a program's call graph and data flow.

    telomare bootstrap    # once, since interpreting the compiler takes minutes
    telomare ir self-host/BuildMain.tel > build.ir
    python3 bench/model/width.py build.ir"""
import collections
import heapq
import re
import sys


def width(edges):
    """Treewidth bound from eliminating a vertex of least degree each time."""
    near = collections.defaultdict(set)
    for x, y in edges:
        if x != y:
            near[x].add(y)
            near[y].add(x)
    size = len(near)
    heap = [(len(n), v) for v, n in near.items()]
    heapq.heapify(heap)
    result = 0
    while heap:
        degree, v = heapq.heappop(heap)
        if v not in near or len(near[v]) != degree:
            continue
        result = max(result, degree)
        around = near.pop(v)
        for a in around:
            near[a] |= around
            near[a] -= {a, v}
            heapq.heappush(heap, (len(near[a]), a))
    return result, size


def data_flow(body):
    """Each binding reads its operands. A decision also reads its arms' results."""
    decisions = []
    for line in body:
        indent = len(line) - len(line.lstrip())
        text = line.strip()
        bound = re.match(r'(v\d+) = (.*)', text)
        result = re.match(r'=> (.*)', text)
        if bound:
            for used in re.findall(r'v\d+', bound[2]):
                yield bound[1], used
        while decisions and decisions[-1][0] >= indent and not text.startswith('else'):
            decisions.pop()
        if result:
            owner = next((v for i, v in reversed(decisions) if i < indent), None)
            for used in re.findall(r'v\d+', result[1]) if owner else []:
                yield owner, used
        if bound and bound[2].startswith('if '):
            decisions.append((indent, bound[1]))


functions, name = {}, None
for line in open(sys.argv[1]):
    if line.startswith(('#', 'main')):
        name = line.split('(')[0].split()[0]
        functions[name] = []
    elif name and line.strip():
        functions[name].append(line)

calls = {(f, g) for f, body in functions.items() for g in re.findall(r'(#\d+)\(', ' '.join(body))
         if g in functions}
bindings = sum(' = ' in line for body in functions.values() for line in body)
print(f"{len(functions)} functions, {bindings} bindings, {len(calls)} call edges")
print(f"call graph: treewidth at most {width(calls)[0]}")
found = sorted(w for w, size in (width(data_flow(body)) for body in functions.values()) if size)
at = lambda q: found[int(q * len(found))]
print(f"data flow: median {at(.5)}, 90% {at(.9)}, 99% {at(.99)}, max {found[-1]}, "
      f"{sum(w <= 10 for w in found) / len(found):.1%} at most 10")
