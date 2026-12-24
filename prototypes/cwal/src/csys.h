#include "sqlite3.h"
#include <stdlib.h>
#ifndef _WIN32 /* there src/sys.zig uses the engine's layer instead */
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <fcntl.h>
#include <unistd.h>
#include <signal.h>
#include <time.h>
#include <string.h>
#include <errno.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <dirent.h>
#endif
