// GNU ld redirects calls from the generated objects in a separate,
// untimed build. Keep the original runtime and machine code intact.
#include "newlang_arena.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static unsigned calls, cons, tails, ops[8];

nl_status __real_nl_x86_call(nl_session *, uint64_t, uint32_t, nl_val, nl_val *);
nl_status __wrap_nl_x86_call(nl_session *s, uint64_t k, uint32_t i, nl_val v, nl_val *out) {
    calls++;
    return __real_nl_x86_call(s, k, i, v, out);
}

nl_status __real_nl_x86_cons(nl_session *, uint64_t, nl_val, nl_val, nl_val *);
nl_status __wrap_nl_x86_cons(nl_session *s, uint64_t k, nl_val a, nl_val b, nl_val *out) {
    cons++;
    return __real_nl_x86_cons(s, k, a, b, out);
}

nl_status __real_nl_x86_tail(nl_session *, uint64_t, nl_val, nl_val *);
nl_status __wrap_nl_x86_tail(nl_session *s, uint64_t k, nl_val v, nl_val *out) {
    tails++;
    return __real_nl_x86_tail(s, k, v, out);
}

nl_status __real_nl_x86_prim2(nl_session *, uint64_t, uint32_t, nl_val, nl_val, nl_val *);
nl_status __wrap_nl_x86_prim2(nl_session *s, uint64_t k, uint32_t op, nl_val a, nl_val b, nl_val *out) {
    if (op >= 8) abort();
    ops[op]++;
    return __real_nl_x86_prim2(s, k, op, a, b, out);
}

void report_calls(const char *name) {
    printf("%s,%u,%u,%u", name, calls, cons, tails);
    for (int i = 0; i < 8; i++) printf(",%u", ops[i]);
    putchar('\n');
    calls = cons = tails = 0;
    memset(ops, 0, sizeof(ops));
}
