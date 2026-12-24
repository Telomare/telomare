#define _POSIX_C_SOURCE 200809L
#include "newlang_arena.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { NATIVE, HELPERS, DIRECT, MODES, ROUNDS = 15, CELLS = 131072 };

#define DECLARE(name) \
    extern const nl_native_program name##_native_prog[]; \
    extern nl_status helpers_##name(nl_session *, nl_val, nl_val *); \
    extern nl_status direct_##name(nl_session *, nl_val, nl_val *)
DECLARE(SumList);
DECLARE(Length);
extern const nl_native_program TailLength_native_prog[];
DECLARE(Gcd);
DECLARE(CheckedCounter);
DECLARE(Mix);
DECLARE(Split);
DECLARE(Tree);
DECLARE(Fib);

typedef struct {
    const char *name;
    const nl_native_program *program;
    nl_native_dispatch_fn helpers, direct;
    nl_val next, answer;
} fixture;

static void check(nl_status st) {
    if (st != NL_OK) {
        fprintf(stderr, "%s\n", nl_status_name(st));
        exit(1);
    }
}

static nl_val pair(nl_session *s, nl_val x, nl_val y) {
    nl_val out;
    check(nl_val_pair(s, x, y, &out));
    return out;
}

static nl_val tree(nl_session *s, unsigned depth) {
    if (!depth) return 0;
    nl_val left = tree(s, depth-1);
    return pair(s, left, tree(s, depth-1));
}

static nl_val stage(nl_session *s, const fixture *f) {
    nl_val i, size;
    if (f->program == Length_native_prog || f->program == TailLength_native_prog ||
        f->program == SumList_native_prog) {
        i = 0;
        for (int j = 0; j < 1000; j++) i = pair(s, 1, i);
        size = 2000;
    } else if (f->program == Gcd_native_prog) {
        i = pair(s, 10946, 6765);
        size = 10946 + 6765 + 1;
    } else if (f->program == Tree_native_prog) {
        i = tree(s, 10);
        size = 1023;
    } else if (f->program == Fib_native_prog) {
        i = size = 15;
    } else if (f->program == Mix_native_prog || f->program == Split_native_prog) {
        i = size = 1000;
    } else {
        i = size = 35;
    }
    nl_val sizes = pair(s, 7, size);
    return pair(s, sizes, pair(s, 7, i));
}

// Start each batch at the same free list. With no collection, dispatch
// can only consume a contiguous prefix. Rebuild that prefix off the clock.
static void rewind_arena(nl_vm_state *vm, int start) {
    if (vm->upper >= vm->cap || vm->upper != vm->in_use || vm->next_free != vm->upper + 1)
        abort();
    for (int i = start; i <= vm->upper; i++) vm->second[i] = 0;
    vm->next_free = start;
    vm->upper = vm->in_use = start-1;
}

static int64_t now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) abort();
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static int compare(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

// Add the host's parse, size, commit, collection and print costs back
// for the three streams used in the original backend measurements.
static void records(const fixture *f) {
    char list[2002] = "[";
    for (int j = 0; j < 1000; j++) {
        list[2*j+1] = '1';
        list[2*j+2] = j == 999 ? ']' : ',';
    }
    const char *text = f->program == Gcd_native_prog ? "(10946,6765)" : list;
    size_t len = strlen(text);
    char expected[32];
    size_t bytes = snprintf(expected, sizeof(expected), "%" PRIu64, f->answer);
    nl_limits limits = {.cells = CELLS, .bank_words = 16, .instructions = 10000000};
    nl_native_program direct = {.slots = 1, .dispatch = f->direct};
    nl_session *s[2];
    check(nl_session_open_native(f->program, &limits, &s[0]));
    check(nl_session_open_native(&direct, &limits, &s[1]));
    double times[2][ROUNDS];
    for (int m = 0; m < 2; m++) check(nl_session_seed_str(s[m], "7", 1, 4096));
    for (int r = 0; r <= ROUNDS; r++) {
        for (int k = 0; k < 2; k++) {
            int m = (r+k)%2, n = 0;
            int64_t begin = now(), elapsed;
            do {
                for (int j = 0; j < 64; j++) {
                    const char *out;
                    size_t size;
                    check(nl_session_step_str(s[m], text, len, 4096, 64, &out, &size));
                    if (size != bytes || memcmp(expected, out, bytes)) abort();
                }
                n += 64;
                elapsed = now() - begin;
            } while (elapsed < 8000000);
            if (r) times[m][r-1] = (double)elapsed/n;
        }
    }
    for (int m = 0; m < 2; m++) {
        nl_session_close(s[m]);
        qsort(times[m], ROUNDS, sizeof(double), compare);
    }
    double a = times[0][ROUNDS/2], b = times[1][ROUNDS/2];
    printf("%-15s %10.2f %10.2f %8.2fx\n", f->name, a, b, a/b);
}

static void run(const fixture *f) {
    nl_session *s;
    const nl_limits limits = {.cells = CELLS, .bank_words = 16, .instructions = 10000000};
    check(nl_session_open_native(f->program, &limits, &s));
    nl_vm_state *vm = (nl_vm_state *)s;
    nl_val boundary = stage(s, f);
#ifdef PROFILE
    extern void report_calls(const char *name);
    nl_val result;
    check(f->program->dispatch(s, boundary, &result));
    report_calls(f->name);
    nl_session_close(s);
    return;
#endif
    int start = vm->next_free;
    nl_native_dispatch_fn fn[] = {f->program->dispatch, f->helpers, f->direct};
    int fresh[MODES], batch = 8192;
    int64_t debits = 0;
    for (int m = 0; m < MODES; m++) {
        nl_val out;
        vm->instructions = limits.instructions;
        check(fn[m](s, boundary, &out));
        if (!nl_val_is_pair(out) || nl_val_fst(s, out) != f->next || nl_val_snd(s, out) != f->answer) {
            fprintf(stderr, "%s: wrong state or output in mode %d\n", f->name, m);
            exit(1);
        }
        if (m == NATIVE) debits = limits.instructions - vm->instructions;
        fresh[m] = vm->next_free - start;
        rewind_arena(vm, start);
        if (fresh[m] < 1) abort();
        int fit = (CELLS - start) / fresh[m];
        if (batch > fit) batch = fit;
    }
    if (batch < 1) abort();

    // Rotate the order. Round zero warms all three paths. Check the state
    // and output on every dispatch, including the timed repetitions.
    double samples[MODES][ROUNDS];
    for (int round = 0; round <= ROUNDS; round++) {
        for (int k = 0; k < MODES; k++) {
            int m = (round + k) % MODES;
            int64_t elapsed = 0, calls = 0;
            do {
                int64_t begin = now();
                for (int j = 0; j < batch; j++) {
                    nl_val out;
                    vm->instructions = limits.instructions;
                    check(fn[m](s, boundary, &out));
                    if (!nl_val_is_pair(out) || vm->first[out & NL_ADDR_MASK] != f->next ||
                        vm->second[out & NL_ADDR_MASK] != f->answer) abort();
                }
                elapsed += now() - begin;
                if (vm->next_free != start + fresh[m]*batch) abort();
                calls += batch;
                rewind_arena(vm, start);
            } while (elapsed < 8000000);
            if (round) samples[m][round-1] = (double)elapsed/calls;
        }
    }
    if (getenv("SAMPLES"))
        for (int j = 0; j < ROUNDS; j++)
            printf("%s,%d,%.3f,%.3f,%.3f\n", f->name, j+1, samples[NATIVE][j],
                   samples[HELPERS][j], samples[DIRECT][j]);
    double median[MODES];
    for (int m = 0; m < MODES; m++) {
        qsort(samples[m], ROUNDS, sizeof(double), compare);
        median[m] = samples[m][ROUNDS/2];
    }
    printf("%-15s %10.2f %10.2f %10.2f %8.2fx %7d %7d %7" PRId64 "\n",
           f->name, median[NATIVE], median[HELPERS], median[DIRECT],
           median[NATIVE]/median[DIRECT], fresh[NATIVE], fresh[HELPERS], debits);
    nl_session_close(s);
}

#define CASE(name, next, output) \
    {#name, name##_native_prog, helpers_##name, direct_##name, next, output}

int main(void) {
    const fixture cases[] = {
        CASE(CheckedCounter, 42, 42), CASE(Gcd, 7, 1), CASE(SumList, 7, 1000),
        CASE(Length, 7, 1000),
        {"TailLength", TailLength_native_prog, helpers_Length, direct_Length, 7, 1000},
        CASE(Mix, 7, 31308384), CASE(Split, 7, 123549), CASE(Tree, 7, 1023),
        CASE(Fib, 7, 610)
    };
#ifdef PROFILE
    puts("case,call,cons,tail,add,monus,mul,lt,eq,divmod,quot,rem");
#else
    puts("case             native_ns helpers_ns  direct_ns native/C   cells C_cells  debits");
#endif
    for (size_t i = 0; i < sizeof(cases)/sizeof(*cases); i++) run(&cases[i]);
    if (getenv("RECORDS")) {
        puts("Full record      native_ns  direct_ns native/C");
        for (size_t i = 0; i < sizeof(cases)/sizeof(*cases); i++) {
            const nl_native_program *p = cases[i].program;
            if (p == Gcd_native_prog || p == SumList_native_prog || p == Length_native_prog)
                records(&cases[i]);
        }
    }
    return 0;
}
