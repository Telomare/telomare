"""An idealized Zen 5 whose clocks only ever see max and +.

A piece of code is then a matrix over (max,+) from the times at which registers,
frame slots and execution resources become ready to the times after it. One
more clock is the time at which everything so far has finished, since a later
write can hide the register that a slow instruction was working on. The constants come from micro.sh. Nothing is fitted to the programs. Missing are
branch mispredictions, cache misses and most limits of the front end."""
import re
import subprocess
import numpy as np

NEVER = float('-inf')
LATENCY = dict(div=11, mul=3, load=4, index=1, forward=7)
PER_CYCLE = dict(front=8, alu=6, load=4, store=2, branch=3, taken=1.6, mul=3, div=1/7)
WINDOW = 448
FLAGS, RBX, RSP, RBP = 16, 3, 4, 5

NAMES = {}
for i, r in enumerate('rax rcx rdx rbx rsp rbp rsi rdi r8 r9 r10 r11 r12 r13 r14 r15'.split()):
    NAMES[r] = i
    if i < 8:
        b = r[1:]
        for x in ('e' + b, b, b[0] + 'l' if b in ('ax', 'bx', 'cx', 'dx') else b + 'l', b[0] + 'h'):
            NAMES.setdefault(x, i)
    else:
        for s in 'dwb':
            NAMES[r + s] = i


def disassemble(path):
    out = subprocess.run(['objdump', '-d', '--no-show-raw-insn', path], capture_output=True, text=True).stdout
    rows = (re.match(r'\s*([0-9a-f]+):\t(.*)', l) for l in out.splitlines())
    return {int(m[1], 16): re.sub(r'\s*<[^>]*>', '', m[2].split('#')[0]).strip() for m in rows if m}


def read_trace(path, code):
    """Rows of the instruction address and the 16 registers before it."""
    t = np.fromfile(path, dtype=np.uint64).reshape(-1, 17)
    return t[np.isin(t[:, 0], np.array(list(code), dtype=np.uint64))]


def memory(x):
    m = re.match(r'(?:%\w+:)?(-?0x[0-9a-f]+)?\((%\w+)?(?:,(%\w+))?(?:,(\d))?\)$', x)
    reg = lambda r: NAMES.get((r or '%')[1:])
    return m and (int(m[1] or '0', 16), reg(m[2]), reg(m[3]), int(m[4] or 1), m[2] == '%rip')


class Instruction:
    """Registers read and written, memory operand, latency and resource."""

    def __init__(self, text):
        self.text = text
        self.reads, self.writes, self.mem = set(), set(), None
        self.load = self.store = False
        self.latency, self.unit = 1, 'alu'
        op, _, rest = text.partition(' ')
        args = re.findall(r'(?:[^,(]|\([^)]*\))+', rest.strip())
        ops = []
        for x in map(str.strip, args):
            if x.startswith('%') and '(' not in x:
                ops.append(('r', NAMES.get(x[1:])))
            elif '(' in x:
                self.mem = memory(x)
                self.reads |= {r for r in self.mem[1:3] if r is not None} if self.mem else set()
                ops.append(('m', None))
            else:
                ops.append(('i', x))
        self.branch = op.startswith('j') or op in ('call', 'ret')
        if self.branch:
            if op[0] == 'j' and op != 'jmp':
                self.reads.add(FLAGS)
            self.reads |= {v for k, v in ops if k == 'r'}
        elif op in ('push', 'pop'):
            # Paired pushes and pops wait for nothing.
            self.unit, self.latency, self.mem = None, 0, None
            self.store = op == 'push'
            self.writes |= {v for k, v in ops if k == 'r'} if op == 'pop' else set()
        elif op in ('cqto', 'cltd'):
            self.reads, self.writes = {0}, {2}
        elif not ops or op.startswith(('nop', 'data16', 'cs', 'endbr', 'xchg')):
            self.unit, self.latency, self.mem = None, 0, None
        else:
            self.compute(op, ops)

    def compute(self, op, ops):
        kind, target = ops[-1]
        sources = {v for k, v in ops[:-1] if k == 'r'}
        self.load = any(k == 'm' for k, _ in ops[:-1])
        if op.startswith('lea'):
            self.load, self.mem, self.writes = False, None, {target}
        elif len(ops) == 1 and op.startswith(('div', 'idiv', 'mul', 'imul')):
            self.reads |= {0, 2} if 'div' in op else {0}
            self.reads |= {target} if kind == 'r' else set()
            self.load, self.writes = kind == 'm', {0, 2, FLAGS}
            self.unit = 'div' if 'div' in op else 'mul'
            self.latency = LATENCY[self.unit]
        elif op.startswith('xor') and ops[0] == ops[-1]:
            self.unit, self.latency, self.writes = None, 0, {target}
        elif op.startswith(('cmp', 'test')) or op in ('bt', 'btq', 'btl'):
            self.reads |= sources | ({target} if kind == 'r' else set())
            self.load, self.writes = self.load or kind == 'm', {FLAGS}
        else:
            move = op.startswith(('mov', 'set'))
            self.reads |= sources | ({FLAGS} if op.startswith(('cmov', 'set', 'adc', 'sbb')) else set())
            if kind == 'r':
                self.writes.add(target)
                if not move and not (op.startswith('imul') and len(ops) == 3):
                    self.reads.add(target)
            else:
                self.store, self.load = True, self.load or not move
            if not move and not op.startswith('cmov'):
                self.writes.add(FLAGS)
            if op.startswith('imul'):
                self.unit, self.latency = 'mul', LATENCY['mul']
            elif move and (self.load or self.store):
                self.unit, self.latency = None, 0
            elif move and op in ('mov', 'movq', 'movabs'):
                self.unit, self.latency = None, 0 if ops[0][0] == 'r' else 1

    @property
    def simple(self):
        """Does the address have no index register? The core renames such slots."""
        return self.mem is not None and self.mem[2] is None


def execute(x, ins, taken, slot):
    """Advance the clocks in x. Only max and + touch them.

    slot names the memory operand if an earlier store to it is known."""
    front = x.get('front', NEVER)
    x['front'] = front + 1 / PER_CYCLE['front']

    def use(unit, now, since=front):
        busy = x.get(unit, NEVER)
        x[unit] = max(busy, since) + 1 / PER_CYCLE[unit]
        return max(now, busy)

    start = max([front] + [x.get(r, NEVER) for r in ins.reads])
    if ins.unit == 'div':
        start = use('div', start, start)
    elif ins.unit:
        start = use(ins.unit, start)
    if ins.branch:
        start = use('branch', start)
    if ins.load:
        start = use('load', start)
        if slot not in x:
            start += LATENCY['load'] + (0 if ins.simple else LATENCY['index'])
        elif ins.simple:
            start = max([front, x[slot]] + [x.get(r, NEVER) for r in ins.reads - set(ins.mem[1:3])])
        else:
            start = max(start + LATENCY['load'], x[slot] + LATENCY['forward'])
    done = start + ins.latency
    for r in ins.writes:
        x[r] = done
    if ins.store:
        ready = use('store', done)
        if slot is not None:
            x[slot] = ready
    if taken:
        x['front'] = max(x['front'], x.get('taken', NEVER))
        done = use('taken', done)
    x['end'] = max(x['end'], done)


CLOCKS = list(range(17)) + list(PER_CYCLE) + ['end']


def simulate(trace, code, window=WINDOW):
    """Cycles of a recorded run, with a finite window and exact addresses."""
    x = dict.fromkeys(CLOCKS, 0.0)
    known, retired = {}, [0.0] * window
    pcs = trace[:, 0].tolist()
    size = dict(zip(sorted(code), np.diff(sorted(code) + [0]).tolist()))
    for i, pc in enumerate(pcs):
        ins = known.get(pc) or known.setdefault(pc, Instruction(code[pc]))
        x['front'] = max(x['front'], retired[i % window])
        slot = None
        if ins.mem:
            offset, base, index, scale, rip = ins.mem
            row = trace[i]
            slot = ('at', offset + (int(row[base + 1]) if base is not None else 0)
                    + (int(row[index + 1]) * scale if index is not None else 0) + (pc if rip else 0))
        taken = ins.branch and i + 1 < len(pcs) and pcs[i + 1] != pc + size[pc]
        execute(x, ins, taken, slot)
        retired[i % window] = x['end']
    return x['end']


def slots(pieces, code):
    """Frame slots that some piece stores to, named by their fixed base register."""
    found = set()
    for body in pieces:
        for pc, _ in body:
            ins = Instruction(code[pc])
            if ins.store and ins.simple and ins.mem[1] in (RBX, RBP):
                found.add(ins.mem[:2])
    return sorted(found)


def matrix(body, code, stored):
    """The (max,+) matrix of a list of (address, taken). Column j says how much
    later each clock is when only clock j holds the code back."""
    states = CLOCKS + stored
    m = np.full((len(states), len(states)), NEVER)
    for j, s in enumerate(states):
        x = dict.fromkeys(states, NEVER)
        x[s] = 0.0
        for pc, taken in body:
            ins = Instruction(code[pc])
            name = ins.mem[:2] if ins.simple else None
            execute(x, ins, taken, name if name in stored else None)
        m[:, j] = [x[t] for t in states]
    return m


def compose(blocks, code):
    """Cycles of a run as the product of the matrices of its blocks. This knows
    neither the window nor any address outside the frame."""
    stored = slots(set(blocks), code)
    known = {b: matrix(b, code, stored) for b in set(blocks)}
    x = np.zeros((len(CLOCKS) + len(stored), 1))
    for b in blocks:
        x = np.max(known[b] + x.T, axis=1, keepdims=True)
    return x[CLOCKS.index('end'), 0]


def multiply(a, b):
    return np.max(a[:, :, None] + b[None, :, :], axis=1)


def then(*ms):
    """Compose in execution order."""
    r = ms[0]
    for m in ms[1:]:
        r = multiply(m, r)
    return r


def eigenvalue(m):
    """Cycles per iteration in the long run: the maximum cycle mean, by Karp."""
    n = len(m)
    d = np.full((n + 1, n), NEVER)
    d[0] = 0
    for k in range(n):
        d[k + 1] = np.max(m + d[k][None, :], axis=1)
    return max(min((d[n, v] - d[k, v]) / (n - k) for k in range(n) if d[k, v] > NEVER)
               for v in range(n) if d[n, v] > NEVER)
