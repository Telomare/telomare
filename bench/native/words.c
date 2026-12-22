// Benchmark-only fast path. Preserve helper calls, the meter and all
// allocations. Anything outside the immediate domain uses the runtime.
#include "newlang_arena.h"

nl_status __real_nl_x86_prim2(nl_session *, uint64_t, uint32_t, nl_val, nl_val, nl_val *);
nl_status __wrap_nl_x86_prim2(nl_session *s, uint64_t site, uint32_t op,
                             nl_val a, nl_val b, nl_val *out) {
    if ((a | b) < NL_PAIR_TAG) {
        switch (op) {
            case NL_X86_PRIM_ADD:
                if (a + b >= NL_PAIR_TAG) break;
                *out = a + b;
                return NL_OK;
            case NL_X86_PRIM_MONUS:
                *out = a > b ? a - b : 0;
                return NL_OK;
            case NL_X86_PRIM_MUL: {
                nl_val product;
                if (__builtin_mul_overflow(a, b, &product) || product >= NL_PAIR_TAG) break;
                *out = product;
                return NL_OK;
            }
            case NL_X86_PRIM_LT: *out = a < b; return NL_OK;
            case NL_X86_PRIM_EQ: *out = a == b; return NL_OK;
        }
    }
    return __real_nl_x86_prim2(s, site, op, a, b, out);
}
