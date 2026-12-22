// Two C implementations of the same steps. The fixtures use only
// small numerals, ordinary pairs, and enough cells to avoid collection.
#include "newlang_arena.h"
#include <stdlib.h>

#ifdef HELPERS
#define ENTRY(name) helpers_##name
static inline nl_val arithmetic(nl_session *s, uint32_t op, nl_val a, nl_val b) {
    nl_val out;
    if (nl_x86_prim2(s, 0, op, a, b, &out) != NL_OK) abort();
    return out;
}
#else
#define ENTRY(name) direct_##name
static inline nl_val arithmetic(nl_session *s, uint32_t op, nl_val a, nl_val b) {
    (void)s;
    switch (op) {
        case NL_X86_PRIM_ADD: return a + b;
        case NL_X86_PRIM_MONUS: return a > b ? a - b : 0;
        case NL_X86_PRIM_MUL: return a * b;
        case NL_X86_PRIM_LT: return a < b;
        default: abort();
    }
}
#endif

static inline nl_val head(nl_session *s, nl_val v) {
    return v < NL_PAIR_TAG ? 0 : ((nl_vm_state *)s)->first[v & NL_ADDR_MASK];
}

static inline nl_val tail(nl_session *s, nl_val v) {
    return v < NL_PAIR_TAG ? (v ? v - 1 : 0) : ((nl_vm_state *)s)->second[v & NL_ADDR_MASK];
}

static inline nl_val remainder_of(nl_session *s, nl_val a, nl_val b) {
#if defined(HELPERS) && defined(CONTROL)
    return arithmetic(s, NL_X86_PRIM_REM, a, b);
#elif defined(HELPERS)
    // Retain the original pair-based reference for comparisons.
    return tail(s, arithmetic(s, NL_X86_PRIM_DIVMOD, a, b));
#else
    (void)s;
    return a % b;
#endif
}

static inline nl_val SumList(nl_session *s, nl_val i, nl_val state) {
    (void)state;
    nl_val total = 0;
    for (; i; i = tail(s, i))
        total = arithmetic(s, NL_X86_PRIM_ADD, total, head(s, i));
    return total;
}

static inline nl_val Length(nl_session *s, nl_val i, nl_val state) {
    (void)state;
    nl_val n = 0;
    for (; i; i = tail(s, i))
        n = arithmetic(s, NL_X86_PRIM_ADD, n, 1);
    return n;
}

static inline nl_val Gcd(nl_session *s, nl_val i, nl_val state) {
    (void)state;
    nl_val a = head(s, i), b = tail(s, i);
    while (b) {
        nl_val r = remainder_of(s, a, b);
        a = b;
        b = r;
    }
    return a;
}

static inline nl_val Mix(nl_session *s, nl_val n, nl_val x) {
    while (n) {
        x = arithmetic(s, NL_X86_PRIM_MUL, x, 48271);
        x = arithmetic(s, NL_X86_PRIM_ADD, x, n);
        x = remainder_of(s, x, 2147483647);
        n = arithmetic(s, NL_X86_PRIM_MONUS, n, 1);
    }
    return x;
}

static inline nl_val Split(nl_session *s, nl_val n, nl_val x) {
    while (n) {
        nl_val t = arithmetic(s, NL_X86_PRIM_ADD, arithmetic(s, NL_X86_PRIM_MUL, 48271, x), n);
        nl_val d = arithmetic(s, NL_X86_PRIM_ADD, 65521, n);
#ifdef HELPERS
        nl_val parts = arithmetic(s, NL_X86_PRIM_DIVMOD, t, d);
        x = arithmetic(s, NL_X86_PRIM_ADD, head(s, parts), tail(s, parts));
#else
        x = t / d + t % d;
#endif
        n = arithmetic(s, NL_X86_PRIM_MONUS, n, 1);
    }
    return x;
}

#ifdef CONTROL
#define RECURSIVE __attribute__((noinline))
#else
#define RECURSIVE
#endif
static RECURSIVE nl_val count(nl_session *s, nl_val i) {
    if (!i) return 0;
    nl_val left = arithmetic(s, NL_X86_PRIM_ADD, 1, count(s, head(s, i)));
    return arithmetic(s, NL_X86_PRIM_ADD, left, count(s, tail(s, i)));
}

static inline nl_val Tree(nl_session *s, nl_val i, nl_val state) {
    (void)state;
    return count(s, i);
}

static RECURSIVE nl_val fib(nl_session *s, nl_val n) {
    if (arithmetic(s, NL_X86_PRIM_LT, n, 2)) return n;
    nl_val a = fib(s, arithmetic(s, NL_X86_PRIM_MONUS, n, 1));
    nl_val b = fib(s, arithmetic(s, NL_X86_PRIM_MONUS, n, 2));
    return arithmetic(s, NL_X86_PRIM_ADD, a, b);
}

static inline nl_val Fib(nl_session *s, nl_val i, nl_val state) {
    (void)state;
    return fib(s, i);
}

static inline nl_val CheckedCounter(nl_session *s, nl_val i, nl_val state) {
    return arithmetic(s, NL_X86_PRIM_ADD, state, i);
}

// All variants read the staged boundary and return an arena pair.
#define STEP(name, next) \
nl_status ENTRY(name)(nl_session *s, nl_val boundary, nl_val *out) { \
    nl_val args = tail(s, boundary), state = head(s, args); \
    nl_val value = name(s, tail(s, args), state); \
    return nl_x86_cons(s, 0, next, value, out); \
}
STEP(SumList, state)
STEP(Length, state)
STEP(Gcd, state)
STEP(Mix, state)
STEP(Split, state)
STEP(Tree, state)
STEP(Fib, state)
STEP(CheckedCounter, value)
