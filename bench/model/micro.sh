#!/usr/bin/env bash
# Measure the latencies and rates that machine.py assumes, in cycles per body.
# CPU=4 bench/model/micro.sh
set -eu
work=$(mktemp -d)
measure() { cat > "$work/mb.c" <<C
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <linux/perf_event.h>
#include <sys/syscall.h>
#include <sys/ioctl.h>
static uint64_t buf[64] __attribute__((aligned(64)));
int main(){struct perf_event_attr a;memset(&a,0,sizeof a);a.size=sizeof a;a.type=0;a.config=0;a.exclude_kernel=1;int f=syscall(SYS_perf_event_open,&a,0,-1,-1,0);uint64_t x,y;read(f,&x,8);
__asm__ volatile("push %%rbp\n mov %0,%%rbx\n lea 256(%0),%%rbp\n mov \$123456789,%%r9\n mov \$48271,%%r8\n mov \$0,%%r10\n xor %%r11,%%r11\n mov \$20000,%%ecx\n .p2align 6\n1:\n.rept 100\n$2\n.endr\n dec %%ecx\n jnz 1b\n pop %%rbp"::"r"(buf):"rax","rbx","rcx","rdx","r8","r9","r10","r11","r12","r13","memory","cc");
read(f,&y,8);printf("%-44s %6.2f\n","$1",(y-x)/2e6);}
C
"${CC:-cc}" -w -O1 -o "$work/mb" "$work/mb.c" && taskset -c "${CPU:-0}" "$work/mb"; }
measure "div latency, 27-bit / 16-bit" 'xor %%edx,%%edx\n mov %%r9,%%rax\n add %%r10,%%rax\n div %%r8\n mov %%rdx,%%r10\n and \$0,%%r10'
measure "div latency, 48-bit / 31-bit (and+add=2)" 'xor %%edx,%%edx\n mov \$123456789012345,%%rax\n add %%r10,%%rax\n mov \$2147483647,%%r8d\n div %%r8\n mov %%rdx,%%r10\n and \$0,%%r10'
measure "div throughput, 27-bit / 16-bit" 'xor %%edx,%%edx\n mov %%r9,%%rax\n div %%r8'
measure "imul latency" 'imul %%r8,%%r9'
measure "imul throughput" 'mov %%r9,%%rax\n imul %%r8,%%rax'
measure "sub \$1,0x20(rbx) chain" 'subq \$1,0x20(%%rbx)'
measure "store/load slot chain (rbp)" 'mov %%rax,8(%%rbp)\n mov 8(%%rbp),%%rax'
measure "store/load slot chain + add" 'mov %%rax,8(%%rbp)\n mov 8(%%rbp),%%rax\n add \$1,%%rax'
measure "two slots in a chain" 'mov %%rax,8(%%rbp)\n mov 8(%%rbp),%%rdx\n mov %%rdx,16(%%rbp)\n mov 16(%%rbp),%%rax'
measure "store/load indexed" 'xor %%r11,%%r11\n mov %%rax,(%%rbx,%%r11,8)\n mov (%%rbx,%%r11,8),%%rax'
measure "load latency (indexed)" 'mov (%%rbx,%%rax,8),%%rax\n and \$0,%%rax'
measure "taken branch" 'jmp 2f\n nop\n nop\n2:'
measure "loads" 'mov (%%rbx),%%rax\n mov 8(%%rbx),%%rax\n mov 16(%%rbx),%%rax\n mov 24(%%rbx),%%rax'
measure "stores" 'mov %%rax,(%%rbx)\n mov %%rax,8(%%rbx)\n mov %%rax,16(%%rbx)\n mov %%rax,24(%%rbx)'
measure "24 adds" '.rept 4\n add \$1,%%rax\n add \$1,%%rdx\n add \$1,%%r8\n add \$1,%%r9\n add \$1,%%r10\n add \$1,%%r11\n.endr'
measure "untaken branches x4" 'js 9f\n js 9f\n js 9f\n js 9f\n9:'
