/* Issue #303: counts fsync and fdatasync calls for bench/commit_modes.zig.
 * Build: cc -shared -fPIC -O2 -o commit_modes_syncs.so commit_modes_syncs.c -ldl
 * Use:   LD_PRELOAD=./commit_modes_syncs.so zova_commit_modes_benchmark ...
 * The benchmark finds `zova_bench_syncs` with dlsym; Linux only. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdatomic.h>

_Atomic unsigned long long zova_bench_syncs;

int fsync(int fd) {
    static int (*real)(int);
    if (!real) real = (int (*)(int))dlsym(RTLD_NEXT, "fsync");
    atomic_fetch_add_explicit(&zova_bench_syncs, 1, memory_order_relaxed);
    return real(fd);
}

int fdatasync(int fd) {
    static int (*real)(int);
    if (!real) real = (int (*)(int))dlsym(RTLD_NEXT, "fdatasync");
    atomic_fetch_add_explicit(&zova_bench_syncs, 1, memory_order_relaxed);
    return real(fd);
}
