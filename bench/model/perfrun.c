/* Run a command and count its user-space events, including child processes.
     cc -O2 -o perfrun bench/model/perfrun.c
     ./perfrun branches COMMAND...    or    ./perfrun fills COMMAND...
   Five events fit the counters of a Zen 5 core at once. */
#define _GNU_SOURCE
#include <linux/perf_event.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

struct event {
  const char *name;
  uint32_t type;
  uint64_t config;
};
#define RAW(event, unit) PERF_TYPE_RAW, (event) | (unit) << 8
static const struct event groups[2][5] = {
  {{"cycles", PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES},
   {"instructions", PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS},
   {"mispredicts", RAW(0xc3, 0)}, {"loads", RAW(0x29, 1)}, {"stores", RAW(0x29, 2)}},
  {{"cycles", PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES},
   {"instructions", PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS},
   {"fill_l2", RAW(0x44, 1)}, {"fill_l3", RAW(0x44, 2)}, {"fill_mem", RAW(0x44, 0x48)}}};

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec + 1e-9 * (double)t.tv_nsec;
}

int main(int argc, char **argv) {
  if (argc < 3 || (strcmp(argv[1], "branches") && strcmp(argv[1], "fills"))) {
    fprintf(stderr, "usage: perfrun branches|fills COMMAND...\n");
    return 2;
  }
  const struct event *events = groups[!strcmp(argv[1], "fills")];
  int fds[5];
  for (int k = 0; k < 5; k++) {
    struct perf_event_attr a = {.size = sizeof a, .type = events[k].type,
      .config = events[k].config, .disabled = 1, .enable_on_exec = 1,
      .inherit = 1, .exclude_kernel = 1, .exclude_hv = 1};
    fds[k] = (int)syscall(SYS_perf_event_open, &a, 0, -1, -1, 0);
    if (fds[k] < 0) { perror("perf_event_open"); return 1; }
  }
  double start = now();
  pid_t child = fork();
  if (child < 0) { perror("fork"); return 1; }
  if (!child) {
    execvp(argv[2], argv + 2);
    perror(argv[2]);
    _exit(127);
  }
  int status;
  if (waitpid(child, &status, 0) < 0) { perror("waitpid"); return 1; }
  fprintf(stderr, "seconds=%.2f", now() - start);
  for (int k = 0; k < 5; k++) {
    uint64_t count;
    if (read(fds[k], &count, sizeof count) != sizeof count) return 1;
    fprintf(stderr, " %s=%lu", events[k].name, count);
  }
  fputc('\n', stderr);
  return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
