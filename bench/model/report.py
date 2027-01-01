"""Compare the machine in machine.py with measurements. See run.sh."""
import collections
import csv
import math
import sys
import time
import numpy as np
from machine import *

work = sys.argv[1]
rows = list(csv.DictReader(open(f'{work}/counts.csv')))
cycles = {r['label']: float(r['cycles']) for r in rows}
first = {}
for r in rows:
    first.setdefault(r['label'].split('/')[0], r['label'])


def spread(xs):
    xs = sorted(abs(math.log2(x)) for x in xs)
    return 'median %.2fx, p90 %.2fx, worst %.2fx' % tuple(2 ** xs[i] for i in (len(xs) // 2, int(.9 * len(xs)), -1))


def load(p):
    code = disassemble(f'{work}/{p}')
    return code, read_trace(f'{work}/{p}.trace', code)


def cut(code, trace, starts):
    """The pieces of a run between the given positions, as (address, taken)."""
    pcs = trace[:, 0].tolist()
    order = sorted(code)
    after = dict(zip(order, order[1:]))
    jumps = {pc: Instruction(code[pc]).branch for pc in set(pcs)}
    steps = [(pc, jumps[pc] and q != after.get(pc)) for pc, q in zip(pcs, pcs[1:])]
    steps.append((pcs[-1], False))
    return [tuple(steps[a:b]) for a, b in zip(starts, starts[1:])]


def visits(p):
    """Cut a run at every visit to its most frequent loop header."""
    code, trace = load(p)
    pcs = trace[:, 0].tolist()
    meter = [pc for pc in pcs if re.match(r'subq\s+\$0x1,0x20\(%rbx\)', code[pc])]
    header = collections.Counter(meter).most_common(1)[0][0]
    return code, cut(code, trace, [i for i, pc in enumerate(pcs) if pc == header])


# A result that nobody reads still takes its time.
for text, expected in (('mov (%rsi),%rax', 4), ('div %rcx', 11)):
    code = {0: text, 1: 'mov %rdi,%rax'}
    assert abs(compose([((0, False), (1, False))], code) - expected) < 1
    assert abs(simulate(np.array([[pc] + [0] * 16 for pc in code]), code) - expected) < 1

print('''Whole runs. Trace knows all addresses and the window, and
matrices is the product over the blocks. Blocks is the sum of the cost of each basic block repeated by itself.''')
print(f"{'program':28s} {'measured':>9s} {'trace':>6s} {'matrices':>8s} {'blocks/trace':>12s}")
model, matrices, blocks = [], [], []
for p, name in first.items():
    code, trace = load(p)
    c = simulate(trace, code)
    pcs, start, kinds, starts = trace[:, 0].tolist(), 0, collections.defaultdict(list), [0]
    for i, pc in enumerate(pcs):
        if Instruction(code[pc]).branch:
            kinds[tuple(pcs[start:i + 1])].append(start)
            start = i + 1
            starts.append(start)
    if starts[-1] < len(pcs):
        starts.append(len(pcs))
    alone = 0
    for key, seen in kinds.items():
        again = np.tile(trace[seen[0]:seen[0] + len(key)], (20, 1))
        alone += (simulate(again, code) - simulate(again[:10 * len(key)], code)) / 10 * len(seen)
    model.append(c / cycles[name])
    matrices.append(compose(cut(code, trace, starts), code) / cycles[name])
    blocks.append(alone / c)
    print(f'{name:28.28s} {cycles[name]:9.0f} {model[-1]:6.2f} {matrices[-1]:8.2f} {blocks[-1]:12.2f}', flush=True)
print('trace against measurement:', spread(model))
print('matrices against measurement:', spread(matrices))
print(f'blocks against trace: from {min(blocks):.2f}x to {max(blocks):.2f}x\n')

print('Loops. The eigenvalue of one iteration against the slope between two inputs.')
for p in 'SumList Length TailLength Mix Split Dot Primes MapCalls Nested'.split():
    code, runs = visits(p)
    body, seen = collections.Counter(runs).most_common(1)[0]
    value = eigenvalue(matrix(body, code, slots([body], code)))
    a, *_, b = [r for r in rows if r['label'].startswith(p + '/')]
    slope = (float(b['cycles']) - float(a['cycles'])) / (float(b['debits']) - float(a['debits']))
    print(f'{p:12s} {len(body):3d} instructions, predicted {value:6.2f}, measured {slope:6.2f}, {value / slope:.2f}'
          f'   ({seen / len(runs):.0%} of visits)')

print('\nBranching recursion. F(n) = start, F(n-2), middle, F(n-1), end.')
code, runs = visits('Fib')
stored = slots(set(runs), code)
sizes = collections.Counter(runs)
start, leaf = runs[0], sizes.most_common(1)[0][0]
i = next(i for i in range(len(runs) - 4) if (runs[i], runs[i + 1], runs[i + 3]) == (start, leaf, leaf))
base = [matrix(b, code, stored) for b in runs[i:i + 5]]
rest = [b for b, _ in sizes.most_common() if b not in (start, leaf, runs[i + 2], runs[i + 4])]
middle = next(b for b in rest if any(runs[j + 1] == start for j in range(len(runs) - 1) if runs[j] == b))
end = next(b for b in rest if b != middle and any(runs[j - 1] == runs[i + 4] and runs[j] == b for j in range(1, len(runs))))
began = time.time()
s, l, m, e = (matrix(b, code, stored) for b in (start, leaf, middle, end))
f = [l, l, then(*base)]
for n in range(3, 31):
    f.append(then(s, f[n - 2], m, f[n - 1], e))
print(f'{len(f)} ranks with {len(l)}x{len(l)} matrices in {time.time() - began:.2f}s')
for n in (15, 25, 30):
    print(f"fib {n}: predicted {np.max(f[n]):9.0f}, measured {cycles[f'Fib/{n}']:9.0f}, {np.max(f[n]) / cycles[f'Fib/{n}']:.2f}")

# The same recursion with two other machines, for the numbers that native-span prints.
push, pop, tick = np.array([[2, NEVER], [2, 0]]), np.array([[-2, NEVER], [NEVER, 0]]), np.array([[1.]])
stack, span = [np.array([[0, NEVER], [0, 0]])] * 2, [np.array([[0.]])] * 2
for n in range(2, 26):
    stack.append(then(push, stack[n - 2], pop, push, stack[n - 1], pop))
    span.append(then(tick, np.maximum(span[n - 1], span[n - 2]), tick))
print(f'fib 25: {np.max(stack[25]):.0f} stack words and a span of {span[25][0, 0] + 3:.0f}')
