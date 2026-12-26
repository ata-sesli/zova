/* Probes of the Windows behaviour that the CWAL port depends on (#304).
 *
 * notes/cwal-windows.md, section 10, lists the questions Microsoft's
 * documentation leaves open. This program answers them on a real Windows
 * system: it uses no Zova code, so an answer says something about Windows
 * and not about the port.
 *
 *   windows_cwal_probe.exe <empty directory> [index rounds]
 *
 * Every check prints one line:
 *   PASS  the design's assumption holds
 *   FAIL  it does not: the note names the consequence. The exit code is 1
 *   INFO  a measurement or a documented alternative; never fails the run
 *
 * It runs itself as a child process for the checks that need two processes.
 */
#define WIN32_LEAN_AND_MEAN
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#undef NTDDI_VERSION
#define NTDDI_VERSION 0x0A000006
#include <windows.h>
#include <winioctl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define RW (GENERIC_READ | GENERIC_WRITE)
#define SHARE_RW (FILE_SHARE_READ | FILE_SHARE_WRITE)
#define SHARE_RWD (SHARE_RW | FILE_SHARE_DELETE)
#define LOCK_BYTE 0x40000000u

#ifndef FILE_RENAME_FLAG_REPLACE_IF_EXISTS
#define FILE_RENAME_FLAG_REPLACE_IF_EXISTS 0x1
#endif
#ifndef FILE_RENAME_FLAG_POSIX_SEMANTICS
#define FILE_RENAME_FLAG_POSIX_SEMANTICS 0x2
#endif
#ifndef FILE_DISPOSITION_FLAG_DELETE
#define FILE_DISPOSITION_FLAG_DELETE 0x1
#endif
#ifndef FILE_DISPOSITION_FLAG_POSIX_SEMANTICS
#define FILE_DISPOSITION_FLAG_POSIX_SEMANTICS 0x2
#endif
#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x2
#endif
/* FILE_INFO_BY_HANDLE_CLASS values from winbase.h. */
#define CLASS_DISPOSITION_EX ((FILE_INFO_BY_HANDLE_CLASS)21)
#define CLASS_RENAME_EX ((FILE_INFO_BY_HANDLE_CLASS)22)

/* FILE_RENAME_INFO with room for the name. */
typedef struct {
    DWORD flags;
    HANDLE root;
    DWORD name_bytes;
    WCHAR name[MAX_PATH];
} RenameInfo;

static int failures;
static WCHAR dir[MAX_PATH];
static WCHAR self_path[MAX_PATH];
static LARGE_INTEGER frequency;

static void check(const char *question, int ok, const char *what) {
    printf("%s  %s  %s\n", ok ? "PASS" : "FAIL", question, what);
    fflush(stdout);
    if (!ok) failures++;
}

static void info(const char *question, const char *what, long long value) {
    printf("INFO  %s  %s: %lld\n", question, what, value);
    fflush(stdout);
}

__attribute__((noreturn)) static void fatal(const char *what) {
    printf("FAIL  setup  %s (error %lu)\n", what, GetLastError());
    fflush(stdout);
    exit(2);
}

static long long now_us(void) {
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return t.QuadPart * 1000000 / frequency.QuadPart;
}

static const WCHAR *in_dir(const WCHAR *name) {
    /* Never freed: a few hundred short paths in a program that exits. */
    WCHAR *out = malloc(MAX_PATH * sizeof(WCHAR));
    if (!out) fatal("memory");
    swprintf(out, MAX_PATH, L"%ls\\%ls", dir, name);
    return out;
}

static HANDLE open_as(const WCHAR *path, DWORD access, DWORD share, DWORD how, DWORD flags) {
    return CreateFileW(path, access, share, NULL, how, FILE_ATTRIBUTE_NORMAL | flags, NULL);
}

static HANDLE must_open(const WCHAR *path, DWORD share) {
    HANDLE h = open_as(path, RW, share, OPEN_ALWAYS, 0);
    if (h == INVALID_HANDLE_VALUE) fatal("open");
    return h;
}

static void write_text(const WCHAR *path, const char *text) {
    HANDLE h = open_as(path, RW, SHARE_RWD, CREATE_ALWAYS, 0);
    DWORD n;
    if (h == INVALID_HANDLE_VALUE || !WriteFile(h, text, (DWORD)strlen(text), &n, NULL)) fatal("write");
    CloseHandle(h);
}

/* Read up to 15 bytes at offset 0. Returns the error, 0 for success. */
static DWORD read_at(HANDLE h, DWORD offset, char *out, DWORD len) {
    OVERLAPPED o = {0};
    DWORD n = 0;
    o.Offset = offset;
    memset(out, 0, len + 1);
    return ReadFile(h, out, len, &n, &o) ? 0 : GetLastError();
}

static DWORD write_at(HANDLE h, DWORD offset, const void *bytes, DWORD len) {
    OVERLAPPED o = {0};
    DWORD n = 0;
    o.Offset = offset;
    return WriteFile(h, bytes, len, &n, &o) ? 0 : GetLastError();
}

static int content_is(HANDLE h, const char *text) {
    char got[16];
    return read_at(h, 0, got, (DWORD)strlen(text)) == 0 && strcmp(got, text) == 0;
}

static int path_is(const WCHAR *path, const char *text) {
    HANDLE h = open_as(path, GENERIC_READ, SHARE_RWD, OPEN_EXISTING, 0);
    int ok;
    if (h == INVALID_HANDLE_VALUE) return 0;
    ok = content_is(h, text);
    CloseHandle(h);
    return ok;
}

/* POSIX-semantics rename through a handle of its own. 0 or the error. */
static DWORD posix_rename(const WCHAR *from, const WCHAR *to, DWORD open_flags) {
    RenameInfo r;
    DWORD err = 0;
    HANDLE h = open_as(from, DELETE | SYNCHRONIZE, SHARE_RWD, OPEN_EXISTING, open_flags);
    if (h == INVALID_HANDLE_VALUE) return GetLastError();
    memset(&r, 0, sizeof r);
    r.flags = FILE_RENAME_FLAG_REPLACE_IF_EXISTS | FILE_RENAME_FLAG_POSIX_SEMANTICS;
    r.name_bytes = (DWORD)(wcslen(to) * sizeof(WCHAR));
    wcscpy(r.name, to);
    if (!SetFileInformationByHandle(h, CLASS_RENAME_EX, &r, sizeof r)) err = GetLastError();
    CloseHandle(h);
    return err;
}

static DWORD posix_delete(const WCHAR *path) {
    DWORD flags = FILE_DISPOSITION_FLAG_DELETE | FILE_DISPOSITION_FLAG_POSIX_SEMANTICS;
    DWORD err = 0;
    HANDLE h = open_as(path, DELETE | SYNCHRONIZE, SHARE_RWD, OPEN_EXISTING, 0);
    if (h == INVALID_HANDLE_VALUE) return GetLastError();
    if (!SetFileInformationByHandle(h, CLASS_DISPOSITION_EX, &flags, sizeof flags)) err = GetLastError();
    CloseHandle(h);
    return err;
}

/* -- locks ---------------------------------------------------------------- */

static int lock_range(HANDLE h, DWORD offset, DWORD len, DWORD flags) {
    OVERLAPPED o = {0};
    o.Offset = offset;
    return LockFileEx(h, flags, 0, len, 0, &o) != 0;
}

static int try_ex(HANDLE h, DWORD b) { return lock_range(h, b, 1, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY); }
static int try_sh(HANDLE h, DWORD b) { return lock_range(h, b, 1, LOCKFILE_FAIL_IMMEDIATELY); }

static int unlock_range(HANDLE h, DWORD offset, DWORD len) {
    OVERLAPPED o = {0};
    o.Offset = offset;
    return UnlockFileEx(h, 0, len, 0, &o) != 0;
}

/* The design's death probe: held if a shared try fails. */
static int held(HANDLE h, DWORD b) {
    if (!try_sh(h, b)) return 1;
    unlock_range(h, b, 1);
    return 0;
}

/* -- child processes ------------------------------------------------------ */

typedef struct {
    HANDLE process, in, out;
} Child;

static Child spawn(const WCHAR *role) {
    SECURITY_ATTRIBUTES inherit = {sizeof inherit, NULL, TRUE};
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    HANDLE child_in, child_out;
    WCHAR line[1024];
    Child c;
    if (!CreatePipe(&child_in, &c.in, &inherit, 0) || !CreatePipe(&c.out, &child_out, &inherit, 0)) fatal("pipe");
    SetHandleInformation(c.in, HANDLE_FLAG_INHERIT, 0);
    SetHandleInformation(c.out, HANDLE_FLAG_INHERIT, 0);
    memset(&si, 0, sizeof si);
    si.cb = sizeof si;
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = child_in;
    si.hStdOutput = child_out;
    si.hStdError = GetStdHandle(STD_ERROR_HANDLE);
    swprintf(line, 1024, L"\"%ls\" --child %ls \"%ls\"", self_path, role, dir);
    if (!CreateProcessW(self_path, line, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) fatal("spawn");
    CloseHandle(child_in);
    CloseHandle(child_out);
    CloseHandle(pi.hThread);
    c.process = pi.hProcess;
    return c;
}

/* The byte the child reported, or -1 if it died. */
static int report(Child *c) {
    char b = 0;
    DWORD n = 0;
    return ReadFile(c->out, &b, 1, &n, NULL) && n == 1 ? b : -1;
}

static void tell(Child *c) {
    DWORD n;
    WriteFile(c->in, "g", 1, &n, NULL);
}

static DWORD reap(Child *c) {
    DWORD code = 0;
    WaitForSingleObject(c->process, INFINITE);
    GetExitCodeProcess(c->process, &code);
    CloseHandle(c->process);
    CloseHandle(c->in);
    CloseHandle(c->out);
    return code;
}

static void say(char b) {
    DWORD n;
    WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), &b, 1, &n, NULL);
}

static void hear(void) {
    char b;
    DWORD n;
    if (!ReadFile(GetStdHandle(STD_INPUT_HANDLE), &b, 1, &n, NULL) || n != 1) ExitProcess(0);
}

static void *map_file(HANDLE h, DWORD size, int writable) {
    HANDLE m = CreateFileMappingW(h, NULL, writable ? PAGE_READWRITE : PAGE_READONLY, 0, size, NULL);
    void *p;
    if (!m) return NULL;
    p = MapViewOfFile(m, writable ? FILE_MAP_READ | FILE_MAP_WRITE : FILE_MAP_READ, 0, 0, size);
    CloseHandle(m);
    return p;
}

/* What Zova records of a store's file (#631). */
typedef struct {
    LONG64 written, size;
} Stamp;

static Stamp stamp_of(const WCHAR *path) {
    FILE_BASIC_INFO b;
    LARGE_INTEGER size;
    Stamp s;
    HANDLE h = open_as(path, FILE_READ_ATTRIBUTES, SHARE_RWD, OPEN_EXISTING, 0);
    if (h == INVALID_HANDLE_VALUE || !GetFileInformationByHandleEx(h, FileBasicInfo, &b, sizeof b) || !GetFileSizeEx(h, &size)) fatal("stamp");
    CloseHandle(h);
    s.written = b.LastWriteTime.QuadPart;
    s.size = size.QuadPart;
    return s;
}

static int same_stamp(Stamp a, Stamp b) { return a.written == b.written && a.size == b.size; }

/* What SQLite does to a database file in a checkpoint: pages written, then
 * FlushFileBuffers. 'w' keeps the size, 'g' grows the file, 't' truncates
 * it. 's' also sets the time explicitly, before the sync. */
static int checkpoint(HANDLE h, char how) {
    static char page[4096];
    LARGE_INTEGER size;
    if (!GetFileSizeEx(h, &size)) return 0;
    page[0]++;
    if (write_at(h, 0, page, sizeof page) || write_at(h, 8192, page, sizeof page)) return 0;
    if (how == 'g' && write_at(h, (DWORD)size.QuadPart, page, sizeof page)) return 0;
    if (how == 't') {
        size.QuadPart -= 4096;
        if (!SetFilePointerEx(h, size, NULL, FILE_BEGIN) || !SetEndOfFile(h)) return 0;
    }
    if (how == 's') {
        FILE_BASIC_INFO b;
        FILETIME now;
        memset(&b, 0, sizeof b);
        GetSystemTimePreciseAsFileTime(&now);
        b.LastWriteTime.LowPart = now.dwLowDateTime;
        b.LastWriteTime.HighPart = (LONG)now.dwHighDateTime;
        if (!SetFileInformationByHandle(h, FileBasicInfo, &b, sizeof b)) return 0;
    }
    return FlushFileBuffers(h) != 0;
}

/* What a CWAL writer has when it is killed: R[1..31] and a slot byte on one
 * handle, `-alive` shared on another, and a mapped, DMS-locked `-shm`. */
enum { KILL_R = 1, KILL_SLOT = 64, KILL_DMS = 128 };

static int child_main(const WCHAR *role) {
    if (wcscmp(role, L"hold-ex") == 0 || wcscmp(role, L"hold-sh") == 0) {
        HANDLE h = must_open(in_dir(L"lock"), SHARE_RWD);
        say((char)(role[5] == L'e' ? try_ex(h, 1) : try_sh(h, 1)));
        hear();
        return 0;
    }
    if (wcscmp(role, L"wait-ex") == 0) {
        HANDLE h = must_open(in_dir(L"lock"), SHARE_RWD);
        say('w');
        say((char)lock_range(h, 1, 1, LOCKFILE_EXCLUSIVE_LOCK));
        hear();
        return 0;
    }
    if (wcscmp(role, L"hold-many") == 0) {
        HANDLE lock = must_open(in_dir(L"lock"), SHARE_RWD);
        HANDLE alive = must_open(in_dir(L"alive"), SHARE_RWD);
        HANDLE shm = must_open(in_dir(L"shm"), SHARE_RW);
        int ok = try_ex(lock, KILL_SLOT) && try_sh(alive, LOCK_BYTE) && try_sh(shm, KILL_DMS);
        DWORD i;
        for (i = 0; i < 31; i++) ok = ok && try_ex(lock, KILL_R + i);
        ok = ok && map_file(shm, 65536, 1) != NULL;
        say((char)ok);
        hear();
        return 0;
    }
    if (wcscmp(role, L"probe") == 0) {
        /* Probe one dead byte in a loop until told to stop. */
        HANDLE h = must_open(in_dir(L"lock"), SHARE_RWD);
        HANDLE stop = must_open(in_dir(L"stop"), SHARE_RWD);
        char got[2];
        int false_alive = 0;
        say('r');
        hear();
        while (read_at(stop, 0, got, 1) != 0 || got[0] != '1') false_alive |= held(h, 5);
        say((char)false_alive);
        return 0;
    }
    if (wcscmp(role, L"target") == 0) {
        /* Hold the rename target open, read it after the rename. */
        HANDLE h = open_as(in_dir(L"final"), RW, SHARE_RWD, OPEN_EXISTING, 0);
        say((char)(h != INVALID_HANDLE_VALUE));
        hear();
        say((char)content_is(h, "old"));
        return 0;
    }
    if (wcscmp(role, L"sqlite-share") == 0) {
        HANDLE h = open_as(in_dir(L"final"), RW, SHARE_RW, OPEN_EXISTING, 0);
        say((char)(h != INVALID_HANDLE_VALUE));
        hear();
        return 0;
    }
    if (wcscmp(role, L"write") == 0) {
        /* Another program writes the same bytes to a member file. */
        HANDLE h = open_as(in_dir(L"member"), RW, SHARE_RW, OPEN_EXISTING, 0);
        say((char)(write_at(h, 0, "same", 4) == 0));
        hear();
        CloseHandle(h);
        say('c');
        hear();
        return 0;
    }
    if (wcscmp(role, L"view-writer") == 0) {
        HANDLE h = must_open(in_dir(L"view"), SHARE_RW);
        volatile LONG64 *p = map_file(h, 4096, 1);
        LONG64 i;
        if (!p) return 3;
        say('r');
        hear();
        for (i = 1; p[1] == 0; i++) InterlockedExchange64(&p[0], i);
        return 0;
    }
    if (wcsncmp(role, L"stamp-", 6) == 0) {
        /* A process with the store open that checkpoints when told to. */
        HANDLE h = must_open(in_dir(L"store"), SHARE_RW);
        Stamp *page = map_file(must_open(in_dir(L"stamp-page"), SHARE_RWD), 4096, 1);
        if (!page) return 3;
        say('r');
        for (;;) {
            char what;
            DWORD n;
            if (!ReadFile(GetStdHandle(STD_INPUT_HANDLE), &what, 1, &n, NULL) || n != 1) return 0;
            if (what == 'c') {
                CloseHandle(h);
                h = NULL;
            } else if (!checkpoint(h, what)) {
                return 3;
            } else {
                *page = stamp_of(in_dir(L"store"));
            }
            say('d');
        }
    }
    if (wcscmp(role, L"suicide") == 0) {
        HANDLE h = must_open(in_dir(L"lock"), SHARE_RWD);
        try_ex(h, 1);
        say('r');
        TerminateProcess(GetCurrentProcess(), 0xC0DE);
        say('x');
        return 0;
    }
    return 4;
}

/* -- the questions -------------------------------------------------------- */

static void probe_system(void) {
    WCHAR root[MAX_PATH], fs[64];
    DWORD serial = 0, flags = 0;
    HANDLE timer;
    if (!GetVolumePathNameW(dir, root, MAX_PATH) || !GetVolumeInformationW(root, NULL, 0, &serial, NULL, &flags, fs, 64)) fatal("volume");
    printf("INFO  system  volume %ls is %ls, drive type %u, flags %lx\n", root, fs, GetDriveTypeW(root), flags);
    check("system", wcscmp(fs, L"NTFS") == 0, "the probe directory is on NTFS");
    timer = CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    info("system", "high-resolution timer available", timer != NULL);
    if (timer) {
        LARGE_INTEGER due;
        long long start = now_us();
        int i;
        due.QuadPart = -500; /* 50 us */
        for (i = 0; i < 200; i++) {
            SetWaitableTimer(timer, &due, 0, NULL, NULL, FALSE);
            WaitForSingleObject(timer, INFINITE);
        }
        info("system", "mean of a 50 us wait, us", (now_us() - start) / 200);
        CloseHandle(timer);
    }
}

static void probe_rename(void) {
    const WCHAR *final = in_dir(L"final");
    HANDLE h, h2;
    void *view;
    Child c;
    DWORD err;

    write_text(final, "old");
    write_text(in_dir(L"new"), "new");
    err = posix_rename(in_dir(L"new"), final, 0);
    info("Q1", "FileRenameInfoEx, no open handle, error", err);
    check("Q1", err == 0 && path_is(final, "new"), "FileRenameInfoEx works through SetFileInformationByHandle");
    err = posix_delete(final);
    info("Q1", "FileDispositionInfoEx, error", err);
    check("Q1", err == 0 && !path_is(final, "new"), "FileDispositionInfoEx works through SetFileInformationByHandle");

    write_text(final, "old");
    write_text(in_dir(L"new"), "new");
    h = open_as(final, RW, SHARE_RWD, OPEN_EXISTING, 0);
    err = posix_rename(in_dir(L"new"), final, 0);
    info("Q2", "target open with FILE_SHARE_DELETE, error", err);
    check("Q2", err == 0 && path_is(final, "new") && content_is(h, "old"), "a target open with FILE_SHARE_DELETE is replaced; the old handle keeps the old file");
    CloseHandle(h);

    write_text(final, "old");
    c = spawn(L"target");
    if (report(&c) != 1) fatal("child");
    write_text(in_dir(L"new"), "new");
    err = posix_rename(in_dir(L"new"), final, 0);
    tell(&c);
    check("Q2", err == 0 && path_is(final, "new") && report(&c) == 1, "the same with the target open in another process");
    reap(&c);

    write_text(final, "old");
    c = spawn(L"sqlite-share");
    if (report(&c) != 1) fatal("child");
    write_text(in_dir(L"new"), "new");
    err = posix_rename(in_dir(L"new"), final, 0);
    info("Q2", "target open without FILE_SHARE_DELETE, error", err);
    check("Q2", err != 0, "a target open without FILE_SHARE_DELETE is refused");
    info("busy", "delete of a file open without FILE_SHARE_DELETE, error", posix_delete(final));
    info("busy", "rename of a file open without FILE_SHARE_DELETE, error", posix_rename(final, in_dir(L"moved"), 0));
    tell(&c);
    reap(&c);
    check("busy", posix_rename(in_dir(L"new"), final, 0) == 0, "the same rename succeeds once the other handle is closed");

    /* Not relied on: a source that stays open. */
    h = open_as(final, RW, SHARE_RWD, OPEN_EXISTING, 0);
    info("rename", "source open with FILE_SHARE_DELETE, error", posix_rename(final, in_dir(L"moved"), 0));
    CloseHandle(h);
    posix_rename(in_dir(L"moved"), final, 0);

    /* A target that a process has mapped. */
    write_text(in_dir(L"new"), "new");
    h = open_as(final, RW, SHARE_RWD, OPEN_EXISTING, 0);
    view = map_file(h, 4096, 1);
    info("rename", "target with a mapped view, error", posix_rename(in_dir(L"new"), final, 0));
    if (view) UnmapViewOfFile(view);
    CloseHandle(h);

    /* A directory with an open file below it. */
    CreateDirectoryW(in_dir(L"standby"), NULL);
    write_text(in_dir(L"standby\\record"), "r");
    h = open_as(in_dir(L"standby\\record"), RW, SHARE_RWD, OPEN_EXISTING, 0);
    err = posix_rename(in_dir(L"standby"), in_dir(L"stores"), FILE_FLAG_BACKUP_SEMANTICS);
    info("dir", "rename of a directory with an open file inside, error", err);
    CloseHandle(h);
    if (err == 0) MoveFileExW(in_dir(L"stores"), in_dir(L"standby"), 0);
    err = MoveFileExW(in_dir(L"standby"), in_dir(L"stores"), 0) ? 0 : GetLastError();
    check("dir", err == 0 && path_is(in_dir(L"stores\\record"), "r"), "the directory can be renamed once the file is closed");

    /* rmdir right after deleting a file another handle has open. */
    h = open_as(in_dir(L"stores\\record"), RW, SHARE_RWD, OPEN_EXISTING, 0);
    err = posix_delete(in_dir(L"stores\\record"));
    check("dir", err == 0 && RemoveDirectoryW(in_dir(L"stores")), "a POSIX delete frees the name while another handle is open, so rmdir succeeds");
    CloseHandle(h);

    write_text(in_dir(L"plain"), "p");
    h = open_as(in_dir(L"plain"), RW, SHARE_RWD, OPEN_EXISTING, 0);
    DeleteFileW(in_dir(L"plain"));
    h2 = open_as(in_dir(L"plain"), RW, SHARE_RWD, OPEN_EXISTING, 0);
    info("dir", "open after DeleteFileW while a handle is open, error", h2 == INVALID_HANDLE_VALUE ? GetLastError() : 0);
    if (h2 != INVALID_HANDLE_VALUE) CloseHandle(h2);
    CloseHandle(h);
}

typedef struct {
    uint64_t index, created;
} Seen;

/* By index, then creation time, so that equal pairs are neighbours. */
static int by_index(const void *a, const void *b) {
    const Seen *x = a, *y = b;
    if (x->index != y->index) return x->index < y->index ? -1 : 1;
    return x->created < y->created ? -1 : x->created > y->created;
}

static uint64_t index_of(HANDLE h, uint64_t *created) {
    BY_HANDLE_FILE_INFORMATION b;
    if (!GetFileInformationByHandle(h, &b)) fatal("file information");
    *created = (uint64_t)b.ftCreationTime.dwHighDateTime << 32 | b.ftCreationTime.dwLowDateTime;
    return (uint64_t)b.nFileIndexHigh << 32 | b.nFileIndexLow;
}

/* Delete and create one name `rounds` times. `replace` installs each new
 * file by a rename over the old one, as a restore would. */
static void probe_index(long rounds, int replace) {
    Seen *seen = malloc((size_t)rounds * sizeof *seen);
    const WCHAR *name = in_dir(L"identity"), *next = in_dir(L"identity.new");
    const char *kind = replace ? "Q3 (replace)" : "Q3 (recreate)";
    long i, same_next = 0, first_repeat = -1, tunneled = 0, repeats = 0, both = 0;
    long long start = now_us();
    if (!seen) fatal("memory");
    for (i = 0; i < rounds; i++) {
        HANDLE h;
        if (!replace) {
            DeleteFileW(name);
            h = open_as(name, RW, SHARE_RWD, CREATE_NEW, 0);
        } else {
            h = open_as(next, RW, SHARE_RWD, CREATE_NEW, 0);
        }
        if (h == INVALID_HANDLE_VALUE) fatal("create");
        seen[i].index = index_of(h, &seen[i].created);
        CloseHandle(h);
        if (replace) {
            HANDLE after;
            if (!MoveFileExW(next, name, MOVEFILE_REPLACE_EXISTING)) fatal("replace");
            after = open_as(name, GENERIC_READ, SHARE_RWD, OPEN_EXISTING, 0);
            if (after == INVALID_HANDLE_VALUE) fatal("reopen");
            index_of(after, &seen[i].created);
            CloseHandle(after);
        }
        if (i > 0) {
            same_next += seen[i].index == seen[i - 1].index;
            tunneled += seen[i].created == seen[i - 1].created;
        }
    }
    info(kind, "rounds", rounds);
    info(kind, "milliseconds", (now_us() - start) / 1000);
    info(kind, "rounds that kept the creation time", tunneled);
    printf("INFO  %s  first indexes %016llx %016llx %016llx\n", kind, (unsigned long long)seen[0].index, (unsigned long long)seen[1].index, (unsigned long long)seen[2].index);
    /* The first round whose index an earlier round had, for the first file. */
    for (i = 1; i < rounds && first_repeat < 0; i++)
        if (seen[i].index == seen[0].index) first_repeat = i;
    info(kind, "round at which the first file's index came back (-1: never)", first_repeat);
    qsort(seen, (size_t)rounds, sizeof *seen, by_index);
    for (i = 1; i < rounds; i++) {
        if (seen[i].index != seen[i - 1].index) continue;
        repeats++;
        both += seen[i].created == seen[i - 1].created;
    }
    info(kind, "repeated indexes", repeats);
    info(kind, "repeated indexes with an equal creation time", both);
    check(kind, same_next == 0, "a recreated file never has the index of the file it replaces");
    check(kind, both == 0, "no index repeats together with its creation time");
    free(seen);
}

static void probe_locks(void) {
    const WCHAR *path = in_dir(L"lock");
    HANDLE a = must_open(path, SHARE_RWD), b = must_open(path, SHARE_RWD), x = must_open(path, SHARE_RWD), d;
    HANDLE content;
    char got[16];
    long long start, elapsed;
    DWORD avail = 0;
    char *view;
    int unlocks;
    Child c;

    /* (a) The file is empty: every lock here is past its end. */
    check("Q4 (a)", try_ex(a, 1) && !try_ex(b, 1) && !try_sh(b, 1), "two handles of one process exclude each other");
    check("Q4 (a)", try_ex(b, 2), "a lock covers only its byte");
    unlock_range(b, 2, 1);
    d = must_open(path, SHARE_RWD);
    CloseHandle(d);
    check("Q4 (a)", !try_sh(b, 1), "closing another handle of the file releases nothing");
    /* Why the OS layer tracks its own locks: a handle's shared try over its
     * own exclusive lock may succeed, and then takes a second unlock. */
    info("Q4 (a)", "a shared try over the handle's own exclusive lock succeeds", try_sh(a, 1));
    for (unlocks = 0; unlocks < 3 && !try_ex(b, 1); unlocks++) unlock_range(a, 1, 1);
    info("Q4 (a)", "unlocks until another handle could lock the byte", unlocks);
    check("Q4 (a)", unlocks > 0 && unlocks < 3, "the byte is free after at most two unlocks");
    unlock_range(b, 1, 1);

    /* (b) */
    check("Q4 (b)", try_sh(a, 1) && try_sh(b, 1) && !try_ex(x, 1), "shared locks coexist and exclude an exclusive one");
    c = spawn(L"hold-sh");
    check("Q4 (b)", report(&c) == 1, "a shared lock of another process coexists");
    unlock_range(a, 1, 1);
    unlock_range(b, 1, 1);
    check("Q4 (b)", !try_ex(x, 1), "and excludes an exclusive one");
    tell(&c);
    reap(&c);
    check("Q4 (b)", try_ex(x, 1) && !try_sh(a, 1), "until it goes");
    unlock_range(x, 1, 1);

    /* (c) */
    try_ex(a, 1);
    start = now_us();
    check("Q4 (c)", !try_ex(b, 1), "a try fails while the lock is held");
    elapsed = now_us() - start;
    check("Q4 (c)", elapsed < 100000, "at once");
    c = spawn(L"wait-ex");
    report(&c);
    Sleep(100);
    PeekNamedPipe(c.out, NULL, 0, NULL, &avail, NULL);
    check("Q4 (c)", avail == 0, "a wait is still blocked after 100 ms");
    unlock_range(a, 1, 1);
    check("Q4 (c)", report(&c) == 1 && !try_sh(a, 1), "and gets the lock when it is released");
    tell(&c);
    reap(&c);

    /* (d) The shared probe. */
    c = spawn(L"hold-ex");
    report(&c);
    check("Q4 (d)", held(a, 1) && held(a, 1) && held(b, 1) && !try_sh(a, 1), "the probe sees a live owner and leaves its lock");
    check("Q4 (d)", !held(a, 3), "and reports a free byte as free");
    TerminateProcess(c.process, 1);
    reap(&c);
    check("Q4 (d)", !held(a, 1), "after the owner's process ended, the probe says so");
    {
        /* Two processes probing one dead byte must not see each other. */
        Child p[2];
        int i, seen_alive = 0;
        write_text(in_dir(L"stop"), "0");
        for (i = 0; i < 2; i++) p[i] = spawn(L"probe");
        for (i = 0; i < 2; i++) report(&p[i]);
        for (i = 0; i < 2; i++) tell(&p[i]);
        start = now_us();
        while (now_us() - start < 1000000) seen_alive |= held(a, 5);
        write_text(in_dir(L"stop"), "1");
        for (i = 0; i < 2; i++) seen_alive |= report(&p[i]);
        for (i = 0; i < 2; i++) reap(&p[i]);
        check("Q4 (d)", !seen_alive, "three handles that probe one dead byte for a second never see each other");
    }

    /* (e) */
    c = spawn(L"hold-sh");
    report(&c);
    TerminateProcess(c.process, 1);
    reap(&c);
    check("Q4 (e)", try_ex(a, 1), "a killed shared holder's lock is gone once its process ended");
    unlock_range(a, 1, 1);
    d = must_open(path, SHARE_RWD);
    try_ex(d, 1);
    CloseHandle(d);
    check("Q4 (e)", try_ex(a, 1), "closing the holding handle releases at once");
    unlock_range(a, 1, 1);
    c = spawn(L"suicide");
    report(&c);
    check("Q4 (e)", reap(&c) == 0xC0DE && try_ex(a, 1), "a process that terminates itself does not return and keeps no lock");
    unlock_range(a, 1, 1);

    /* Exact ranges. */
    lock_range(a, 10, 4, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY);
    info("ranges", "unlock of one byte of a locked run succeeds", unlock_range(a, 11, 1));
    unlock_range(a, 10, 4);

    /* Mandatory locks against content. */
    content = must_open(in_dir(L"content"), SHARE_RWD);
    write_at(content, 0, "0123456789", 10);
    d = must_open(in_dir(L"content"), SHARE_RWD);
    try_ex(content, LOCK_BYTE);
    check("mandatory", read_at(d, 0, got, 10) == 0 && write_at(d, 0, "0", 1) == 0, "a lock at 0x40000000 does not block content");
    try_ex(content, 5);
    info("mandatory", "ReadFile over an exclusively locked byte, error", read_at(d, 0, got, 10));
    view = map_file(d, 0, 0); /* a read-only mapping cannot exceed the file */
    check("mandatory", view != NULL && view[5] == '5', "a mapped view reads a locked byte");
    if (view) UnmapViewOfFile(view);
    CloseHandle(d);
    CloseHandle(content);
    CloseHandle(a);
    CloseHandle(b);
    CloseHandle(x);
}

static int by_value(const void *a, const void *b) {
    long long x = *(const long long *)a, y = *(const long long *)b;
    return x < y ? -1 : x > y;
}

static void probe_kill(void) {
    enum { ROUNDS = 200 };
    static long long first[ROUNDS], last[ROUNDS];
    HANDLE lock = must_open(in_dir(L"lock"), SHARE_RWD);
    HANDLE alive = must_open(in_dir(L"alive"), SHARE_RWD);
    HANDLE shm = must_open(in_dir(L"shm"), SHARE_RW);
    int i, late = 0, slot_after_r = 0, alive_after_dms = 0, split = 0, truncate_failed = 0, truncate_error = 0;
    LARGE_INTEGER zero = {0};
    for (i = 0; i < ROUNDS; i++) {
        Child c = spawn(L"hold-many");
        long long start, t_r = 0, t_slot = 0, t_alive = 0, t_dms = 0;
        if (report(&c) != 1) fatal("child");
        TerminateProcess(c.process, 1);
        start = now_us();
        /* Without waiting for the process: what another writer sees. The
         * second of each pair is read first, so an order seen is real. */
        while (!t_r || !t_slot || !t_alive || !t_dms) {
            long long t = now_us() - start + 1;
            int slot_held = held(lock, KILL_SLOT), alive_held;
            if (!t_r && !held(lock, KILL_R)) {
                t_r = t;
                /* R[m] free now: is the slot still held after that? */
                if (held(lock, KILL_SLOT)) slot_after_r++;
            }
            if (!t_slot && !slot_held) t_slot = t;
            if (!t_dms && try_ex(shm, KILL_DMS)) {
                t_dms = t;
                /* A first opener truncates here, as winLockSharedMemory. */
                SetFilePointerEx(shm, zero, NULL, FILE_BEGIN);
                if (!SetEndOfFile(shm)) {
                    truncate_failed++;
                    truncate_error = (int)GetLastError();
                }
                unlock_range(shm, KILL_DMS, 1);
                alive_held = !try_ex(alive, LOCK_BYTE);
                if (alive_held) alive_after_dms++;
                else unlock_range(alive, LOCK_BYTE, 1);
            }
            if (!t_alive && try_ex(alive, LOCK_BYTE)) {
                unlock_range(alive, LOCK_BYTE, 1);
                t_alive = t;
            }
            if (now_us() - start > 10000000) fatal("a killed process still holds a lock after 10 s");
        }
        first[i] = min(min(t_r, t_slot), min(t_alive, t_dms));
        last[i] = max(max(t_r, t_slot), max(t_alive, t_dms));
        split += first[i] != last[i];
        reap(&c);
    }
    qsort(first, ROUNDS, sizeof first[0], by_value);
    qsort(last, ROUNDS, sizeof last[0], by_value);
    info("Q5", "rounds", ROUNDS);
    info("Q5", "first lock free after a kill, median us", first[ROUNDS / 2]);
    info("Q5", "last lock free after a kill, median us", last[ROUNDS / 2]);
    info("Q5", "last lock free after a kill, maximum us", last[ROUNDS - 1]);
    info("Q5", "rounds in which the locks did not go together", split);
    info("Q5", "rounds with R[m] free and the writer slot still held", slot_after_r);
    info("Q5", "rounds with the DMS byte free and -alive still held", alive_after_dms);
    info("Q7", "truncates refused while the dying process still had its view", truncate_failed);
    info("Q7", "their error", truncate_error);
    check("Q5", last[ROUNDS - 1] < 1000000, "every lock of a killed process is free within one second");

    for (i = 0; i < 50; i++) {
        Child c = spawn(L"hold-many");
        DWORD b;
        report(&c);
        TerminateProcess(c.process, 1);
        reap(&c);
        for (b = KILL_R; b <= 31; b++) late += held(lock, b);
        late += held(lock, KILL_SLOT) + !try_ex(alive, LOCK_BYTE) + !try_ex(shm, KILL_DMS);
        unlock_range(alive, LOCK_BYTE, 1);
        unlock_range(shm, KILL_DMS, 1);
    }
    check("Q5", late == 0, "every lock is free once the process handle is signalled");

    /* Q7: a live view blocks the truncate; its end unblocks it. */
    {
        Child c = spawn(L"hold-many");
        DWORD err;
        report(&c);
        SetFilePointerEx(shm, zero, NULL, FILE_BEGIN);
        err = SetEndOfFile(shm) ? 0 : GetLastError();
        info("Q7", "truncate of a file with a live view, error", err);
        check("Q7", err != 0, "a mapped view blocks a truncate");
        TerminateProcess(c.process, 1);
        reap(&c);
        check("Q7", SetEndOfFile(shm), "which succeeds after the process ended");
    }
    CloseHandle(lock);
    CloseHandle(alive);
    CloseHandle(shm);
}

static void probe_directory_flush(void) {
    HANDLE h = open_as(dir, GENERIC_READ | GENERIC_WRITE, SHARE_RWD, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS);
    if (h == INVALID_HANDLE_VALUE) {
        info("Q6", "open of a directory for writing, error", GetLastError());
        return;
    }
    info("Q6", "FlushFileBuffers on a directory handle, error", FlushFileBuffers(h) ? 0 : GetLastError());
    CloseHandle(h);
    h = open_as(dir, GENERIC_READ, SHARE_RWD, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS);
    info("Q6", "the same on a read-only handle, error", FlushFileBuffers(h) ? 0 : GetLastError());
    CloseHandle(h);
}

static FILE_BASIC_INFO times(const WCHAR *path) {
    FILE_BASIC_INFO b;
    HANDLE h = open_as(path, FILE_READ_ATTRIBUTES, SHARE_RWD, OPEN_EXISTING, 0);
    if (h == INVALID_HANDLE_VALUE || !GetFileInformationByHandleEx(h, FileBasicInfo, &b, sizeof b)) fatal("times");
    CloseHandle(h);
    return b;
}

/* Same-size writes by another process, `pause_ms` after the times were read.
 * Without a pause a write can fall into the clock tick of the one before. */
static void change_time_rounds(const char *kind, DWORD pause_ms) {
    enum { ROUNDS = 100 };
    int i, open_change = 0, open_write = 0, closed_change = 0, closed_write = 0;
    write_text(in_dir(L"member"), "same");
    for (i = 0; i < ROUNDS; i++) {
        FILE_BASIC_INFO before = times(in_dir(L"member")), after;
        Child c;
        Sleep(pause_ms);
        c = spawn(L"write");
        if (report(&c) != 1) fatal("child");
        after = times(in_dir(L"member"));
        open_change += after.ChangeTime.QuadPart != before.ChangeTime.QuadPart;
        open_write += after.LastWriteTime.QuadPart != before.LastWriteTime.QuadPart;
        tell(&c);
        report(&c);
        after = times(in_dir(L"member"));
        closed_change += after.ChangeTime.QuadPart != before.ChangeTime.QuadPart;
        closed_write += after.LastWriteTime.QuadPart != before.LastWriteTime.QuadPart;
        tell(&c);
        reap(&c);
    }
    info(kind, "same-size writes by another process", ROUNDS);
    info(kind, "change time moved while the writer's handle was open", open_change);
    info(kind, "last write time moved while the writer's handle was open", open_write);
    info(kind, "change time moved once the writer closed", closed_change);
    info(kind, "last write time moved once the writer closed", closed_write);
    if (pause_ms == 0) return;
    check(kind, closed_change == ROUNDS, "the change time moves for every write once the writer closed");
    check(kind, closed_write == ROUNDS, "the last write time moves for every write once the writer closed");
}

static void probe_change_time(void) {
    DWORD adjustment = 0, increment = 0;
    BOOL disabled;
    if (GetSystemTimeAdjustment(&adjustment, &increment, &disabled)) info("Q8", "system clock tick, us", increment / 10);
    change_time_rounds("Q8 (no pause)", 0);
    change_time_rounds("Q8 (50 ms pause)", 50);
}

static void order(Child *c, char what) {
    DWORD n;
    if (!WriteFile(c->in, &what, 1, &n, NULL) || report(c) != 'd') fatal("checkpoint child");
}

/* Is the time that a checkpointer reads after its sync, with its handle
 * open, the file's time from then on (#631)? Each round: one or two processes
 * with the store open, a checkpoint, and then the file is looked at again
 * while the handles are open, after they closed, or after a kill. */
static void stamp_rounds(char how, int second, int kill, DWORD pause_ms) {
    enum { ROUNDS = 40 };
    Stamp *page = map_file(must_open(in_dir(L"stamp-page"), SHARE_RWD), 4096, 1);
    int i, open_same = 0, end_same = 0, moved = 0;
    char what[200];
    if (!page) fatal("stamp page");
    for (i = 0; i < ROUNDS; i++) {
        Child a = spawn(L"stamp-a"), b = {0};
        Stamp before = stamp_of(in_dir(L"store")), after;
        if (report(&a) != 'r') fatal("child");
        if (second) {
            /* A second process checkpointed earlier; its handle is the last
             * one to go. */
            b = spawn(L"stamp-b");
            if (report(&b) != 'r') fatal("child");
            order(&b, 'w');
        }
        Sleep(20);
        order(&a, how);
        moved += page->written != before.written;
        Sleep(pause_ms);
        open_same += same_stamp(*page, stamp_of(in_dir(L"store")));
        if (kill) {
            TerminateProcess(a.process, 1);
            if (second) TerminateProcess(b.process, 1);
        } else {
            order(&a, 'c');
            if (second) order(&b, 'c');
        }
        /* A child exits at the end of its input. */
        CloseHandle(a.in);
        a.in = NULL;
        if (second) CloseHandle(b.in);
        b.in = NULL;
        reap(&a);
        if (second) reap(&b);
        after = stamp_of(in_dir(L"store"));
        end_same += same_stamp(*page, after);
        if (i == 0) printf("INFO  Q9  recorded %lld, %lld bytes; at the end %lld, %lld bytes\n", (long long)page->written, (long long)page->size, (long long)after.written, (long long)after.size);
    }
    snprintf(what, sizeof what, "%s%s, %lu ms, %s", how == 'w' ? "same size" : how == 'g' ? "grown" : how == 't' ? "truncated" : "time set", second ? ", two processes" : "", pause_ms, kill ? "killed" : "closed");
    printf("INFO  Q9  %s: of %d, %d moved the time, %d as recorded while open, %d at the end\n", what, ROUNDS, moved, open_same, end_same);
    check("Q9", moved == ROUNDS && open_same == ROUNDS && end_same == ROUNDS, what);
    UnmapViewOfFile(page);
}

static void probe_stamp(void) {
    static char zeros[65536];
    HANDLE h = must_open(in_dir(L"store"), SHARE_RW);
    int kill, second;
    if (write_at(h, 0, zeros, sizeof zeros)) fatal("store");
    CloseHandle(h);
    for (kill = 0; kill < 2; kill++) {
        for (second = 0; second < 2; second++) {
            stamp_rounds('w', second, kill, 0);
            stamp_rounds('w', second, kill, 100);
            stamp_rounds('g', second, kill, 0);
            stamp_rounds('t', second, kill, 0);
            stamp_rounds('s', second, kill, 0);
        }
    }
}

/* -- a power loss --------------------------------------------------------- */

static int diskpart(const char *fmt, ...) {
    char script[2048];
    WCHAR line[1024];
    va_list args;
    int rc;
    va_start(args, fmt);
    vsnprintf(script, sizeof script, fmt, args);
    va_end(args);
    write_text(in_dir(L"diskpart.txt"), script);
    swprintf(line, 1024, L"diskpart /s \"%ls\\diskpart.txt\" > \"%ls\\diskpart.log\"", dir, dir);
    rc = _wsystem(line);
    if (rc != 0) {
        swprintf(line, 1024, L"type \"%ls\\diskpart.log\"", dir);
        _wsystem(line);
    }
    return rc == 0;
}

/* Is the recorded time on the disk once the sync returned, so that the file
 * has it after a power loss too? A small virtual disk is copied sector by
 * sector right after the checkpoints, with the files open, and the copy is
 * mounted: Windows then replays the journal, as after a power loss. */
static void probe_stamp_power_loss(void) {
    enum { FILES = 4, MIB = 64 };
    static const char how[FILES] = {'w', 'g', 't', 's'};
    static const char *const name[FILES] = {"same size", "grown", "truncated", "time set"};
    static char zeros[65536], chunk[1 << 20];
    WCHAR mount[MAX_PATH], volume[MAX_PATH], path[MAX_PATH];
    Stamp recorded[FILES], old[FILES];
    HANDLE file[FILES], h, disk, copy, original;
    VOLUME_DISK_EXTENTS extents;
    LARGE_INTEGER at;
    DWORD n;
    long long got = 0;
    int i;
    CreateDirectoryW(in_dir(L"mnt"), NULL);
    CreateDirectoryW(in_dir(L"mnt2"), NULL);
    if (!diskpart("create vdisk file=\"%ls\\disk.vhd\" maximum=%d type=fixed\nselect vdisk file=\"%ls\\disk.vhd\"\nattach vdisk\ncreate partition primary\nformat fs=ntfs quick\nassign mount=\"%ls\\mnt\"\n", dir, MIB, dir, dir)) fatal("virtual disk");
    for (i = 0; i < FILES; i++) {
        swprintf(path, MAX_PATH, L"%ls\\mnt\\store%d", dir, i);
        h = must_open(path, SHARE_RW);
        if (write_at(h, 0, zeros, sizeof zeros) || !FlushFileBuffers(h)) fatal("store");
        CloseHandle(h);
        old[i] = stamp_of(path);
    }
    swprintf(mount, MAX_PATH, L"%ls\\mnt\\", dir);
    if (!GetVolumeNameForVolumeMountPointW(mount, volume, MAX_PATH)) fatal("volume name");
    volume[wcslen(volume) - 1] = 0;
    h = open_as(volume, RW, SHARE_RW, OPEN_EXISTING, 0);
    if (h == INVALID_HANDLE_VALUE || !DeviceIoControl(h, IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS, NULL, 0, &extents, sizeof extents, &n, NULL)) fatal("volume");
    /* The files as they were are on the disk, not only in the journal. */
    if (!FlushFileBuffers(h)) fatal("volume flush");
    CloseHandle(h);
    swprintf(path, MAX_PATH, L"\\\\.\\PhysicalDrive%lu", extents.Extents[0].DiskNumber);
    disk = open_as(path, GENERIC_READ, SHARE_RW, OPEN_EXISTING, 0);
    copy = open_as(in_dir(L"copy.vhd"), RW, 0, CREATE_ALWAYS, 0);
    if (disk == INVALID_HANDLE_VALUE || copy == INVALID_HANDLE_VALUE) fatal("disk copy");
    Sleep(1000);
    for (i = 0; i < FILES; i++) {
        swprintf(path, MAX_PATH, L"%ls\\mnt\\store%d", dir, i);
        file[i] = must_open(path, SHARE_RW);
        if (!checkpoint(file[i], how[i])) fatal("checkpoint");
        recorded[i] = stamp_of(path);
    }
    while (got < (long long)MIB << 20) {
        if (!ReadFile(disk, chunk, sizeof chunk, &n, NULL)) fatal("disk read");
        if (n == 0) break;
        if (!WriteFile(copy, chunk, n, &n, NULL)) fatal("disk copy write");
        got += n;
    }
    CloseHandle(disk);
    for (i = 0; i < FILES; i++) CloseHandle(file[i]);
    if (!diskpart("select vdisk file=\"%ls\\disk.vhd\"\ndetach vdisk\n", dir)) fatal("detach");
    /* A fixed virtual disk is its sectors and a footer of 512 bytes. */
    original = open_as(in_dir(L"disk.vhd"), GENERIC_READ, SHARE_RW, OPEN_EXISTING, 0);
    at.QuadPart = (long long)MIB << 20;
    if (original == INVALID_HANDLE_VALUE || !SetFilePointerEx(original, at, NULL, FILE_BEGIN) || !ReadFile(original, chunk, 512, &n, NULL) || n != 512 || memcmp(chunk, "conectix", 8) != 0) fatal("disk footer");
    if (!SetFilePointerEx(copy, at, NULL, FILE_BEGIN) || !WriteFile(copy, chunk, 512, &n, NULL)) fatal("copy footer");
    CloseHandle(original);
    CloseHandle(copy);
    if (!diskpart("select vdisk file=\"%ls\\copy.vhd\"\nattach vdisk\nselect partition 1\nassign mount=\"%ls\\mnt2\"\n", dir, dir)) fatal("attach the copy");
    info("Q9", "bytes of the disk copied", got);
    for (i = 0; i < FILES; i++) {
        Stamp after;
        char what[200];
        swprintf(path, MAX_PATH, L"%ls\\mnt2\\store%d", dir, i);
        after = stamp_of(path);
        printf("INFO  Q9  power loss, %s: before %lld, recorded %lld (%lld bytes), after %lld (%lld bytes)\n", name[i], (long long)old[i].written, (long long)recorded[i].written, (long long)recorded[i].size, (long long)after.written, (long long)after.size);
        snprintf(what, sizeof what, "after a power loss the file has the recorded size and time: %s", name[i]);
        check("Q9", recorded[i].written != old[i].written && same_stamp(recorded[i], after), what);
    }
    diskpart("select vdisk file=\"%ls\\copy.vhd\"\ndetach vdisk\n", dir);
}

/* A ReadFile that returns less than a view already showed is stale. */
static void probe_view(void) {
    HANDLE h = must_open(in_dir(L"view"), SHARE_RW);
    char zeros[4096] = {0};
    volatile LONG64 *p;
    Child c;
    long i, stale_read = 0, stale_view = 0;
    write_at(h, 0, zeros, sizeof zeros);
    p = map_file(h, 4096, 1);
    if (!p) fatal("view");
    c = spawn(L"view-writer");
    report(&c);
    tell(&c);
    for (i = 0; i < 200000; i++) {
        LONG64 seen = p[0], got = 0;
        OVERLAPPED o = {0};
        DWORD n;
        if (!ReadFile(h, &got, sizeof got, &n, &o)) fatal("read");
        stale_read += got < seen;
        if ((i & 63) == 0) {
            LONG64 mapped;
            volatile LONG64 *q;
            seen = p[0];
            q = map_file(h, 4096, 0);
            if (!q) fatal("second view");
            mapped = q[0];
            UnmapViewOfFile((void *)q);
            stale_view += mapped < seen;
        }
    }
    p[1] = 1;
    reap(&c);
    info("view", "ReadFile results older than the mapped value", stale_read);
    check("view", stale_view == 0, "a new mapped view is never older than another view");
    UnmapViewOfFile((void *)p);
    CloseHandle(h);
}

static void probe_identity(void) {
    HANDLE a = must_open(in_dir(L"linked"), SHARE_RWD), b;
    BY_HANDLE_FILE_INFORMATION x, y;
    WCHAR p[MAX_PATH], q[MAX_PATH];
    if (!CreateHardLinkW(in_dir(L"link2"), in_dir(L"linked"), NULL)) fatal("hard link");
    b = open_as(in_dir(L"LINK2"), GENERIC_READ, SHARE_RWD, OPEN_EXISTING, 0);
    if (b == INVALID_HANDLE_VALUE || !GetFileInformationByHandle(a, &x) || !GetFileInformationByHandle(b, &y)) fatal("identity");
    check("identity", x.nNumberOfLinks == 2 && x.nFileIndexLow == y.nFileIndexLow && x.nFileIndexHigh == y.nFileIndexHigh && x.dwVolumeSerialNumber == y.dwVolumeSerialNumber, "a second hard link shows two links and the same identity");
    GetFinalPathNameByHandleW(a, p, MAX_PATH, FILE_NAME_NORMALIZED);
    GetFinalPathNameByHandleW(b, q, MAX_PATH, FILE_NAME_NORMALIZED);
    printf("INFO  identity  final paths %ls and %ls\n", p, q);
    CloseHandle(a);
    CloseHandle(b);
}

int wmain(int argc, WCHAR **argv) {
    long rounds = 200000;
    QueryPerformanceFrequency(&frequency);
    GetModuleFileNameW(NULL, self_path, MAX_PATH);
    if (argc == 4 && wcscmp(argv[1], L"--child") == 0) {
        wcscpy(dir, argv[3]);
        return child_main(argv[2]);
    }
    if (argc < 2 || !GetFullPathNameW(argv[1], MAX_PATH, dir, NULL)) {
        fprintf(stderr, "usage: windows_cwal_probe <empty directory> [index rounds]\n");
        return 2;
    }
    if (argc > 2) rounds = wcstol(argv[2], NULL, 10);
    if (rounds < 3) rounds = 3;
    CreateDirectoryW(dir, NULL);
    probe_system();
    probe_rename();
    probe_locks();
    probe_kill();
    probe_directory_flush();
    probe_change_time();
    probe_stamp();
    probe_stamp_power_loss();
    probe_view();
    probe_identity();
    probe_index(rounds, 0);
    probe_index(rounds, 1);
    printf("%d failed\n", failures);
    return failures != 0;
}
