/* Statement-journal spill study: counts SQLite temporary files (names
 * starting with "etilqs_") and the bytes written to them, for
 * src/stmt_journal_benchmark.zig.
 * Build: cc -shared -fPIC -O2 -o stmt_journal_tmpio.so stmt_journal_tmpio.c -ldl
 * Use:   LD_PRELOAD=./stmt_journal_tmpio.so zova_stmt_journal_benchmark ...
 * The benchmark finds `zova_bench_tmpio` with dlsym; Linux only. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/types.h>
#include <unistd.h>

struct tmpio { _Atomic unsigned long long opens, bytes; };
struct tmpio zova_bench_tmpio;

#define MAX_FD 4096
static _Atomic unsigned char is_tmp[MAX_FD];

static void note_open(int fd, const char *path) {
    if (fd < 0 || fd >= MAX_FD) return;
    int tmp = path && strstr(path, "etilqs_") != NULL;
    atomic_store(&is_tmp[fd], (unsigned char)tmp);
    if (tmp) atomic_fetch_add(&zova_bench_tmpio.opens, 1);
}

static void note_write(int fd, ssize_t n) {
    if (n > 0 && fd >= 0 && fd < MAX_FD && atomic_load(&is_tmp[fd]))
        atomic_fetch_add(&zova_bench_tmpio.bytes, (unsigned long long)n);
}

#define OPEN_WRAPPER(name)                                                   \
    int name(const char *path, int flags, ...) {                            \
        static int (*real)(const char *, int, ...);                         \
        if (!real) real = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, #name); \
        mode_t mode = 0;                                                     \
        if (flags & (O_CREAT | O_TMPFILE)) {                                 \
            va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); \
        }                                                                    \
        int fd = real(path, flags, mode);                                    \
        note_open(fd, path);                                                 \
        return fd;                                                           \
    }
OPEN_WRAPPER(open)
OPEN_WRAPPER(open64)

#define OPENAT_WRAPPER(name)                                                 \
    int name(int dirfd, const char *path, int flags, ...) {                 \
        static int (*real)(int, const char *, int, ...);                    \
        if (!real) real = (int (*)(int, const char *, int, ...))dlsym(RTLD_NEXT, #name); \
        mode_t mode = 0;                                                     \
        if (flags & (O_CREAT | O_TMPFILE)) {                                 \
            va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); \
        }                                                                    \
        int fd = real(dirfd, path, flags, mode);                             \
        note_open(fd, path);                                                 \
        return fd;                                                           \
    }
OPENAT_WRAPPER(openat)
OPENAT_WRAPPER(openat64)

ssize_t write(int fd, const void *buf, size_t n) {
    static ssize_t (*real)(int, const void *, size_t);
    if (!real) real = (ssize_t (*)(int, const void *, size_t))dlsym(RTLD_NEXT, "write");
    ssize_t r = real(fd, buf, n);
    note_write(fd, r);
    return r;
}

ssize_t pwrite(int fd, const void *buf, size_t n, off_t off) {
    static ssize_t (*real)(int, const void *, size_t, off_t);
    if (!real) real = (ssize_t (*)(int, const void *, size_t, off_t))dlsym(RTLD_NEXT, "pwrite");
    ssize_t r = real(fd, buf, n, off);
    note_write(fd, r);
    return r;
}

ssize_t pwrite64(int fd, const void *buf, size_t n, off_t off) {
    static ssize_t (*real)(int, const void *, size_t, off_t);
    if (!real) real = (ssize_t (*)(int, const void *, size_t, off_t))dlsym(RTLD_NEXT, "pwrite64");
    ssize_t r = real(fd, buf, n, off);
    note_write(fd, r);
    return r;
}
