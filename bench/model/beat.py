"""The best a heartbeat schedule can do for Fib with unlimited workers.

Times are in debits. After every BEAT debits of its own work, a task offers the
oldest call it has not started yet. The new task begins DELAY debits later."""

BEAT = 4000


def run(n, start, delay):
    """Finish time and tasks created by one task that evaluates fib n."""
    now, own, waiting, tasks = start, 0, [], 0

    def spend(debits):
        nonlocal now, own, tasks
        beat = (own + debits) // BEAT > own // BEAT
        own, now = own + debits, now + debits
        for call in waiting if beat else []:
            if call['done'] is None:
                call['done'], more = run(call['n'], now + delay, delay)
                tasks += 1 + more
                break

    def fib(n):
        nonlocal now
        spend(1)
        if n < 2:
            return
        waiting.append({'n': n - 1, 'done': None})
        fib(n - 2)
        spend(1)
        call = waiting.pop()
        if call['done'] is None:
            fib(n - 1)
        else:
            now = max(now, call['done'])
        spend(1)

    fib(n)
    return now, tasks


def work(n):
    return 1 if n < 2 else 3 + work(n - 1) + work(n - 2)


for n in (18, 21, 24, 27):
    for delay in (0, 2000, 5000):
        time, tasks = run(n, 0, delay)
        print(f"fib {n}: work {work(n)}, delay {delay}, time {time}, "
              f"speedup {work(n) / time:.2f}, tasks {tasks}")
