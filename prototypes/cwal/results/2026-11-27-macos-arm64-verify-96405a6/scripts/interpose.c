/* Counts sync calls of an unmodified binary through dyld interposition. */
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/param.h>
#include <unistd.h>
static void report(const char *what, int fd) {
  char path[MAXPATHLEN] = "?", line[MAXPATHLEN + 64];
  fcntl(fd, F_GETPATH, path);
  const char *base = strrchr(path, '/');
  int n = snprintf(line, sizeof line, "SYNC %s %s\n", what, base ? base + 1 : path);
  write(2, line, n);
}
int my_fsync(int fd) { report("fsync", fd); return fsync(fd); }
int my_fcntl(int fd, int cmd, ...) {
  va_list ap; va_start(ap, cmd);
  void *arg = va_arg(ap, void *);
  va_end(ap);
  if (cmd == F_FULLFSYNC) report("F_FULLFSYNC", fd);
  if (cmd == F_BARRIERFSYNC) report("F_BARRIERFSYNC", fd);
  return fcntl(fd, cmd, arg);
}
int my_fdatasync(int fd);
#define INTERPOSE(n, o) __attribute__((used)) static struct { const void *n_, *o_; } ip_##o __attribute__((section("__DATA,__interpose"))) = { (const void *)n, (const void *)o };
INTERPOSE(my_fsync, fsync)
INTERPOSE(my_fcntl, fcntl)
