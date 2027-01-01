"""Which events predict cycles? Fit nonnegative weights on all programs but one,
minimizing relative error, and predict that one. Every program counts the same.

usage: fit.py COUNTS [EVENT=NUMBER ...]   (events of another run to predict)"""
import collections
import csv
import sys
import numpy as np
from scipy.optimize import nnls

rows = [{k: v if k == 'label' else float(v) for k, v in r.items()} for r in csv.DictReader(open(sys.argv[1]))]
other = {k: float(v) for k, v in (a.split('=') for a in sys.argv[2:])}
name = lambda r: r['label'].split('/')[0]
fills = ['fill_l2', 'fill_l3', 'fill_mem']
models = [['debits'], ['debits', 'fresh'], ['instructions'], ['instructions', 'mispredicts'],
          ['instructions'] + fills, ['instructions', 'mispredicts'] + fills]


def fit(rs, events):
    count = collections.Counter(map(name, rs))
    w = np.array([count[name(r)] ** -.5 for r in rs])
    a = np.array([[r[e] / r['cycles'] for e in events] for r in rs])
    return nnls(a * w[:, None], w)[0]


programs = sorted(set(map(name, rows)))
print(f'{len(rows)} runs of {len(programs)} programs, leaving one program out')
for events in models:
    errors = []
    for p in programs:
        weights = fit([r for r in rows if name(r) != p], events)
        for r in rows:
            if name(r) == p:
                guess = sum(w * r[e] for w, e in zip(weights, events))
                errors.append((abs(np.log2(guess / r['cycles'])), r['label']))
    size = [e for e, _ in errors]
    weights = fit(rows, events)
    print(f"{' + '.join(events)}\n  median {2 ** np.median(size):.2f}x, p90 {2 ** np.quantile(size, .9):.2f}x, "
          f"worst {2 ** max(size):.1f}x ({max(errors)[1]}), weights {np.round(weights, 2)}")
    if all(e in other for e in events + ['cycles']):
        guess = sum(w * other[e] for w, e in zip(weights, events))
        print(f"  predicts {guess:.3g} of {other['cycles']:.3g} cycles, {other['cycles'] / guess:.2f}x")
