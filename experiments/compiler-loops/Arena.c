/* Trusted, local, little-endian study files only. Run a complete annotated
   boundary directly so neither input parsing nor marshaling is timed. */
#include <stdio.h>
#include <time.h>
#include <assert.h>
#include "runtime.c"

static void check(nl_status status) {
  if (status != NL_OK) {
    fprintf(stderr, "%s\n", nl_status_name(status));
    exit(1);
  }
}

#ifndef NATIVE
static void *read_array(FILE *f, size_t n) {
  if (!n) return NULL;
  void *p = malloc(n);
  assert(p && fread(p, 1, n, f) == n);
  return p;
}

static int load(FILE *f) {
  int32_t header[2], h[6];
  assert(sizeof(nl_instr) == 32 && fread(header, sizeof header, 1, f) == 1);
  int root = header[0];
  bodies = calloc(root + 1, sizeof(body));
  assert(bodies);
  size_t slots = 0, instructions = 0;
  for (int j = 0; j < header[1]; j++) {
    assert(fread(h, sizeof h, 1, f) == 1 && h[0] >= 0 && h[0] <= root);
    body *b = bodies + h[0];
    b->prog.slots = h[1];
    b->prog.fuel_slots = h[2];
    b->prog.instr_count = h[3];
    b->prog.bitmap = read_array(f, h[4]);
    b->prog.indices = read_array(f, h[5]);
    b->prog.code = read_array(f, h[3] * sizeof(nl_instr));
    slots += h[1];
    instructions += h[3];
    if (h[0] != root) {
      b->frame = calloc(h[1], sizeof(nl_val));
      assert(b->frame);
    }
  }
  fprintf(stderr, "%d bodies, %zu instructions, %zu slots\n", header[1], instructions, slots);
  return root;
}

#endif
static nl_val read_value(FILE *f, nl_session *s) {
  nl_val v, rev = 0;
  for (;;) {
    assert(fread(&v, sizeof v, 1, f) == 1);
    if (v != UINT64_MAX) break;
    nl_val x = read_value(f, s);
    check(nl_val_pair(s, x, rev, &rev));
  }
  assert(v < NL_PAIR_TAG);
  while (rev) {
    nl_val x, xs;
    check(host_split(s, rev, &x, &xs));
    check(nl_val_pair(s, x, v, &v));
    rev = xs;
  }
  return v;
}

static void write_value(nl_session *s, nl_val v) {
  nl_val pair = UINT64_MAX;
  while (is_ordinary(v)) {
    assert(fwrite(&pair, sizeof pair, 1, stdout) == 1);
    write_value(s, s->vm.first[addr_of(v)]);
    v = s->vm.second[addr_of(v)];
  }
  assert(v < NL_PAIR_TAG && fwrite(&v, sizeof v, 1, stdout) == 1);
}

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec * 1e-9;
}

#ifndef NATIVE
int main(int argc, char **argv) {
  assert(argc == 4);
  FILE *f = fopen(argv[1], "rb");
  assert(f);
  int root = load(f);
  fclose(f);
  nl_session *s;
  nl_limits lim = nl_default_limits();
  lim.cells = atoi(argv[3]);
  lim.instructions = INT64_MAX;
  check(nl_session_open(&bodies[root].prog, &lim, &s));
  f = fopen(argv[2], "rb");
  assert(f);
  nl_val x = read_value(f, s), y;
  fclose(f);
  double start = now();
  check(dispatch(s, x, &y));
  fprintf(stderr, "execute %.6f s, %lld dispatches, %u collections\n",
          now()-start, (long long)(lim.instructions-s->vm.instructions), collections);
#ifdef TRACE
  fprintf(stderr, "%llu spine pairs\n", (unsigned long long)spine_steps);
#endif
  write_value(s, y);
  nl_session_close(s);
  for (int i = 0; i <= root; i++) {
    free(bodies[i].frame);
    free((void *)bodies[i].prog.code);
    free((void *)bodies[i].prog.bitmap);
    free((void *)bodies[i].prog.indices);
  }
  free(bodies);
}
#endif
