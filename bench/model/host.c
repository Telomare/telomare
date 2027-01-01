/* Run one dispatch of a native step, staged like any other record.
   host STATE INPUT LABEL        count hardware events, print one CSV row
   host STATE INPUT LABEL TRACE  single-step it and record every instruction
   Commit and printing are excluded. The arena is large enough that no
   dispatch collects, and it is rewound between repetitions. */
#define _GNU_SOURCE
#include "newlang_arena.h"
#include <inttypes.h>
#include <linux/perf_event.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

extern const nl_native_program prog_native_prog[];
extern char __executable_start;
static const char *label, *trace;
static uint64_t *rows;
static size_t steps;
enum { ROUNDS = 9, GROUPS = 2, EVENTS = 5, COLUMNS = 17, MAX_STEPS = 2000000 };

/* AMD event numbers. The processor counts five at a time. */
#define RAW(event, unit) ((event) | ((unit) << 8))
static const struct { uint32_t type; uint64_t config; } events[GROUPS][EVENTS] = {
  {{0, PERF_COUNT_HW_CPU_CYCLES}, {0, PERF_COUNT_HW_INSTRUCTIONS}, {4, RAW(0x29, 1)}, {4, RAW(0x29, 2)}, {4, RAW(0xc3, 0)}},
  {{0, PERF_COUNT_HW_CPU_CYCLES}, {4, RAW(0xc2, 0)}, {4, RAW(0x44, 1)}, {4, RAW(0x44, 2)}, {4, RAW(0x44, 0x48)}}
};

static void fail(const char *what) { fprintf(stderr, "%s: %s\n", label, what); exit(1); }

static int open_event(int group, int k, int leader) {
  struct perf_event_attr a = {.size = sizeof a, .type = events[group][k].type, .config = events[group][k].config,
    .disabled = leader < 0, .exclude_kernel = 1, .exclude_hv = 1, .read_format = PERF_FORMAT_GROUP};
  int fd = (int)syscall(SYS_perf_event_open, &a, 0, -1, leader, 0);
  if (fd < 0) fail("cannot count events, see /proc/sys/kernel/perf_event_paranoid");
  return fd;
}

static int order(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return (x > y) - (x < y);
}

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec * 1e9 + (double)t.tv_nsec;
}

static void trap(int sig, siginfo_t *info, void *context) {
  static const int regs[16] = {REG_RAX, REG_RCX, REG_RDX, REG_RBX, REG_RSP, REG_RBP, REG_RSI, REG_RDI,
    REG_R8, REG_R9, REG_R10, REG_R11, REG_R12, REG_R13, REG_R14, REG_R15};
  greg_t *g = ((ucontext_t *)context)->uc_mcontext.gregs;
  (void)sig; (void)info;
  if (steps == MAX_STEPS) {
    static const char message[] = "too many instructions to trace\n";
    _exit(write(2, message, sizeof message - 1) < 0 ? 3 : 2);
  }
  uint64_t *row = rows + COLUMNS * steps++;
  row[0] = (uint64_t)g[REG_RIP] - (uint64_t)&__executable_start;
  for (int k = 0; k < 16; k++) row[k + 1] = (uint64_t)g[regs[k]];
}

static nl_status record(nl_session *s, nl_val boundary, nl_val *out) {
  __asm__ volatile("pushfq\n orq $256,(%%rsp)\n popfq" ::: "cc", "memory");
  nl_status st = prog_native_prog[0].dispatch(s, boundary, out);
  __asm__ volatile("pushfq\n andq $~256,(%%rsp)\n popfq" ::: "cc", "memory");
  return st;
}

static nl_status count(nl_session *s, nl_val boundary, nl_val *out) {
  nl_vm_state *vm = (nl_vm_state *)s;
  int start = vm->next_free, used = vm->in_use;
  int64_t budget = vm->instructions;
  double begin = now(), sample[GROUPS][EVENTS][ROUNDS];
  nl_status st = prog_native_prog[0].dispatch(s, boundary, out);
  if (st) return st;
  double once = now() - begin;
  int64_t debits = budget - vm->instructions;
  int fresh = vm->next_free - start, reps = once > 2e6 ? 1 : (int)(2e6 / once) + 1;
  for (int g = 0; g < GROUPS; g++) {
    int fd[EVENTS];
    for (int k = 0; k < EVENTS; k++) fd[k] = open_event(g, k, k ? fd[0] : -1);
    for (int r = -1; r < ROUNDS; r++) {
      uint64_t v[EVENTS + 1];
      ioctl(fd[0], PERF_EVENT_IOC_RESET, PERF_IOC_FLAG_GROUP);
      ioctl(fd[0], PERF_EVENT_IOC_ENABLE, PERF_IOC_FLAG_GROUP);
      for (int j = 0; j < reps; j++) {
        vm->next_free = start; vm->in_use = used; vm->instructions = budget;
        if ((st = prog_native_prog[0].dispatch(s, boundary, out))) return st;
      }
      ioctl(fd[0], PERF_EVENT_IOC_DISABLE, PERF_IOC_FLAG_GROUP);
      if (vm->next_free != start + fresh) fail("the step collected, use a smaller input");
      if (read(fd[0], v, sizeof v) != sizeof v) fail("lost a counter");
      for (int k = 0; r >= 0 && k < EVENTS; k++) sample[g][k][r] = (double)v[k + 1] / reps;
    }
    for (int k = EVENTS - 1; k >= 0; k--) close(fd[k]);
  }
  printf("%s,%" PRId64 ",%d", label, debits, fresh);
  for (int g = 0; g < GROUPS; g++) for (int k = g; k < EVENTS; k++) {
    qsort(sample[g][k], ROUNDS, sizeof(double), order);
    printf(",%.2f", sample[g][k][ROUNDS / 2]);
  }
  puts("");
  return st;
}

int main(int argc, char **argv) {
  if (argc < 4) return 1;
  label = argv[3]; trace = argc > 4 ? argv[4] : NULL;
  if (trace) {
    static char stack[1 << 16];
    stack_t alt = {.ss_sp = stack, .ss_size = sizeof stack};
    struct sigaction a = {.sa_sigaction = trap, .sa_flags = SA_SIGINFO | SA_ONSTACK};
    rows = malloc((size_t)MAX_STEPS * COLUMNS * sizeof *rows);
    if (!rows || sigaltstack(&alt, NULL) || sigaction(SIGTRAP, &a, NULL)) fail("cannot trace");
  }
  size_t bytes = (1 + (size_t)prog_native_prog[0].body_count) * sizeof(nl_native_program);
  nl_native_program *module = malloc(bytes);
  if (!module) fail("out of memory");
  memcpy(module, prog_native_prog, bytes);
  module[0].dispatch = trace ? record : count;
  nl_limits limits = {.cells = 1 << 27, .bank_words = 4096, .instructions = 1LL << 50};
  nl_session *s;
  const char *out;
  size_t len;
  nl_status st = nl_session_open_native(module, &limits, &s);
  if (!st) st = nl_session_seed_str(s, argv[1], strlen(argv[1]), 1 << 16);
  if (!st) st = nl_session_step_str(s, argv[2], strlen(argv[2]), 1 << 16, 1 << 28, &out, &len);
  if (st) fail(nl_status_name(st));
  if (trace) {
    FILE *f = fopen(trace, "wb");
    if (!f || fwrite(rows, COLUMNS * sizeof *rows, steps, f) != steps || fclose(f)) fail("cannot write trace");
  }
  return 0;
}
