/* Use the same binary boundary and GC as the arena experiment. */
#define NATIVE
#define nl_x86_prim2 regular_prim2
#include "Arena.c"
#undef nl_x86_prim2
#include "table.h"

#define COUNT (sizeof programs / sizeof *programs)
static nl_val *frames[COUNT];

/* Calls use the existing two-input helper ABI, including spill and root maps. */
nl_status nl_x86_prim2(nl_session *s, uint64_t site_depth, uint32_t op,
                       nl_val fuel, nl_val state, nl_val *out) {
  if (op < 8) return regular_prim2(s, site_depth, op, fuel, state, out);
  const nl_native_program *callee = programs[op-8];
  int slots = s->slots;
  const uint16_t *indices = s->indices;
  const uint8_t *bitmap = s->bitmap;
  nl_ctx ctx = x86_ctx(site_depth);
  int row = indices ? indices[ctx.site] : ctx.site;
  int bytes = (slots + 7) / 8;
  suspended parent = {caller, s->vm.frame, bitmap + (size_t)row * bytes, bytes, fuel};
  while (parent.fuel) {
    caller = &parent;
    s->slots = callee->slots;
    s->bitmap = callee->bitmap;
    s->indices = callee->indices;
    s->vm.frame = frames[op-8];
    nl_val pair;
    nl_status st = callee->dispatch(s, state, &pair);
    s->vm.frame = parent.frame;
    s->slots = slots;
    s->bitmap = bitmap;
    s->indices = indices;
    caller = parent.parent;
    if (st != NL_OK) return st;
    nl_val more = is_ordinary(pair) ? s->vm.first[addr_of(pair)] : 0;
    st = tail_val(s, ctx_protect(ctx, parent.fuel), pair, &state);
    if (st != NL_OK) return st;
    if (!more) break;
    st = tail_val(s, ctx_protect(ctx, state), parent.fuel, &parent.fuel);
    if (st != NL_OK) return st;
  }
  *out = state;
  return NL_OK;
}

int main(int argc, char **argv) {
  assert(argc == 3);
  nl_session *s;
  nl_limits lim = nl_default_limits();
  lim.cells = atoi(argv[2]);
  lim.instructions = INT64_MAX;
  check(nl_session_open_native(programs[ROOT], &lim, &s));
  for (unsigned i = 0; i < COUNT; ++i) {
    if (!programs[i] || i == ROOT) continue;
    frames[i] = calloc(programs[i]->slots, sizeof(nl_val));
    assert(frames[i]);
  }
  FILE *f = fopen(argv[1], "rb");
  assert(f);
  nl_val x = read_value(f, s), y;
  fclose(f);
  double start = now();
  check(programs[ROOT]->dispatch(s, x, &y));
  fprintf(stderr, "execute %.6f s, %u collections\n", now()-start, collections);
  write_value(s, y);
  nl_session_close(s);
  for (unsigned i = 0; i < COUNT; ++i) free(frames[i]);
}
