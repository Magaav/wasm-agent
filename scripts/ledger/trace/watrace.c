/* watrace: record every path a test row asks the filesystem about (06/12/2026).
 *
 * WHY. A row's verdict is reusable only where its inputs are unchanged, and an input is whatever the row
 * asked about - a file it read, a file it looked for and did NOT find, a directory it listed, the program it
 * is. This library is preloaded into the row and every process it starts, and appends one line per question
 * to $WA_TRACE_FILE:
 *
 *     <kind>\t<ok>\t<pid>\t<absolute path>\n   kind: o open-for-read  w open-for-write  s stat/access
 *                                                   d directory listing  x the executable itself
 *     g\t<flag>\t<pid>\t<cwd>\x1f<arg>\x1f<arg>...  a git process says what it was ASKED (flag 1 = its
 *                                                   environment redirects the repository, or the line was cut)
 *
 * WHY GIT'S QUESTION AND NOT ONLY ITS FILES. A commit rewrites .git/index and moves a ref whatever it changed, so
 * a row that ran `git ls-files scripts/` looked - by the files git read - as if every commit were its input
 * (measured 06/12: 52 rows ran again after a documentation-only commit for that alone). What the row learned is
 * the ANSWER; the ledger asks the same question again and compares answers.
 *
 * WHAT IT CANNOT SEE, said here because the ledger's soundness rests on it: a statically linked program
 * (no dynamic loader, so no preload), and a raw syscall this file does not name. `scripts/ledger/test.sh`
 * holds it against strace on real rows; a row it cannot see is a row the ledger must always run.
 *
 * Build: gcc -O2 -fPIC -shared -o watrace.so watrace.c -ldl
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

/* A path the caller may pass as NULL, hidden from the optimizer. glibc declares stat, statx, access and the rest
 * with __nonnull paths, so GCC 13 with glibc 2.39 (Ubuntu 24.04) deletes `path &&` here and in note() once it is
 * inlined. Callers do pass NULL: Rust's std probes statx(AT_FDCWD, NULL, ...), and without this every Rust
 * program under the tracer dies with SIGSEGV (measured 11/12: 509 of 510 Lua rows, exit 139). */
#define MAYBE_NULL(p) ({ const char *p_ = (p); __asm__("" : "+r"(p_)); p_; })

static int trace_fd = -2; /* -2 not tried, -1 off */
static __thread int busy;  /* this library's own questions are not the row's */

/* The kernel, without passing through the syscall() this file itself replaces. */
static long (*raw_syscall)(long, ...);
#define RAW(...) ({ if (!raw_syscall) raw_syscall = dlsym(RTLD_NEXT, "syscall"); raw_syscall(__VA_ARGS__); })

static void trace_open(void) {
  const char *file = getenv("WA_TRACE_FILE");
  if (!file || !*file) { trace_fd = -1; return; }
  trace_fd = -1;
  int fd = (int)RAW(SYS_openat, AT_FDCWD, file, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
  trace_fd = fd < 0 ? -1 : fd;
}

/* One write of at most PIPE_BUF bytes with O_APPEND: lines from many processes do not interleave. */
static void note(char kind, int dirfd, const char *path, int ok) {
  path = MAYBE_NULL(path);
  if (busy) return;
  int saved = errno;
  busy = 1;
  if (trace_fd == -2) trace_open();
  if (trace_fd < 0 || !path) { busy = 0; errno = saved; return; }
  char line[PATH_MAX + 64];
  char base[PATH_MAX];
  size_t n = 0;
  line[n++] = kind; line[n++] = '\t'; line[n++] = ok ? '1' : '0'; line[n++] = '\t';
  n += (size_t)snprintf(line + n, 24, "%ld\t", (long)RAW(SYS_getpid));
  if (path[0] != '/') {
    ssize_t got = -1;
    if (dirfd == AT_FDCWD) {
      if (RAW(SYS_getcwd, base, sizeof base) > 0) got = (ssize_t)strlen(base);
    } else {
      char link[64];
      snprintf(link, sizeof link, "/proc/self/fd/%d", dirfd);
      got = RAW(SYS_readlinkat, AT_FDCWD, link, base, sizeof base - 1);
      if (got > 0) base[got] = 0;
    }
    if (got > 0 && (size_t)got < PATH_MAX - 2) {
      memcpy(line + n, base, (size_t)got); n += (size_t)got;
      if (path[0]) line[n++] = '/';
    }
  }
  size_t len = strlen(path);
  if (n + len + 1 >= sizeof line || n + len + 1 > 4096) { busy = 0; errno = saved; return; }
  memcpy(line + n, path, len); n += len;
  line[n++] = '\n';
  (void)!RAW(SYS_write, trace_fd, line, n);
  busy = 0;
  errno = saved;
}

__attribute__((constructor)) static void watrace_init(void) {
  char exe[PATH_MAX];
  ssize_t got = RAW(SYS_readlinkat, AT_FDCWD, "/proc/self/exe", exe, sizeof exe - 1);
  if (got > 0) { exe[got] = 0; note('x', AT_FDCWD, exe, 1); }
  else return;
  const char *base = strrchr(exe, '/');
  base = base ? base + 1 : exe;
  if (strcmp(base, "git") != 0) return;
  /* A git process: its working directory and its arguments, in one line. */
  if (trace_fd == -2) { busy = 1; trace_open(); busy = 0; }
  if (trace_fd < 0) return;
  char line[4096];
  int redirected = getenv("GIT_DIR") || getenv("GIT_WORK_TREE") || getenv("GIT_INDEX_FILE")
                || getenv("GIT_OBJECT_DIRECTORY") || getenv("GIT_NAMESPACE");
  size_t n = (size_t)snprintf(line, 64, "g\t%d\t%ld\t", redirected ? 1 : 0, (long)RAW(SYS_getpid));
  size_t flag_at = 2;
  if (RAW(SYS_getcwd, line + n, sizeof line - n - 2) <= 0) return;
  n += strlen(line + n);
  int fd = (int)RAW(SYS_openat, AT_FDCWD, "/proc/self/cmdline", O_RDONLY | O_CLOEXEC, 0);
  if (fd < 0) return;
  line[n++] = 0x1f;
  ssize_t r = RAW(SYS_read, fd, line + n, sizeof line - n - 2);
  char probe;
  int cut = r < 0 || RAW(SYS_read, fd, &probe, 1) > 0;
  RAW(SYS_close, fd);
  if (r < 0) r = 0;
  for (ssize_t i = 0; i < r; i++) {
    char c = line[n + (size_t)i];
    if (c == 0) line[n + (size_t)i] = 0x1f;
    else if (c == '\n' || c == '\t' || c == 0x1f) { cut = 1; line[n + (size_t)i] = ' '; }
  }
  n += (size_t)r;
  while (n > 0 && line[n - 1] == 0x1f) n--;
  if (cut) line[flag_at] = '1';
  line[n++] = '\n';
  (void)!RAW(SYS_write, trace_fd, line, n);
}

#define NEXT(name) ({ static __typeof__(&name) real; if (!real) real = dlsym(RTLD_NEXT, #name); real; })
#define WRITES(flags) (((flags) & O_ACCMODE) != O_RDONLY || ((flags) & (O_CREAT | O_TRUNC)))

int open(const char *path, int flags, ...) {
  mode_t mode = 0;
  if (flags & (O_CREAT | O_TMPFILE)) { va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap); }
  int fd = NEXT(open)(path, flags, mode);
  note(WRITES(flags) ? 'w' : ((flags & O_DIRECTORY) ? 'd' : 'o'), AT_FDCWD, path, fd >= 0);
  return fd;
}
int open64(const char *path, int flags, ...) {
  mode_t mode = 0;
  if (flags & (O_CREAT | O_TMPFILE)) { va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap); }
  int fd = NEXT(open64)(path, flags, mode);
  note(WRITES(flags) ? 'w' : ((flags & O_DIRECTORY) ? 'd' : 'o'), AT_FDCWD, path, fd >= 0);
  return fd;
}
int openat(int dirfd, const char *path, int flags, ...) {
  mode_t mode = 0;
  if (flags & (O_CREAT | O_TMPFILE)) { va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap); }
  int fd = NEXT(openat)(dirfd, path, flags, mode);
  note(WRITES(flags) ? 'w' : ((flags & O_DIRECTORY) ? 'd' : 'o'), dirfd, path, fd >= 0);
  return fd;
}
int openat64(int dirfd, const char *path, int flags, ...) {
  mode_t mode = 0;
  if (flags & (O_CREAT | O_TMPFILE)) { va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap); }
  int fd = NEXT(openat64)(dirfd, path, flags, mode);
  note(WRITES(flags) ? 'w' : ((flags & O_DIRECTORY) ? 'd' : 'o'), dirfd, path, fd >= 0);
  return fd;
}

static int mode_writes(const char *mode) { return mode && (strchr(mode, 'w') || strchr(mode, 'a') || strchr(mode, '+')); }
FILE *fopen(const char *path, const char *mode) {
  FILE *f = NEXT(fopen)(path, mode);
  note(mode_writes(mode) ? 'w' : 'o', AT_FDCWD, path, f != NULL);
  return f;
}
FILE *fopen64(const char *path, const char *mode) {
  FILE *f = NEXT(fopen64)(path, mode);
  note(mode_writes(mode) ? 'w' : 'o', AT_FDCWD, path, f != NULL);
  return f;
}

int stat(const char *path, struct stat *out) { int r = NEXT(stat)(path, out); note('s', AT_FDCWD, path, r == 0); return r; }
int lstat(const char *path, struct stat *out) { int r = NEXT(lstat)(path, out); note('s', AT_FDCWD, path, r == 0); return r; }
int stat64(const char *path, struct stat64 *out) { int r = NEXT(stat64)(path, out); note('s', AT_FDCWD, path, r == 0); return r; }
int lstat64(const char *path, struct stat64 *out) { int r = NEXT(lstat64)(path, out); note('s', AT_FDCWD, path, r == 0); return r; }
int fstatat(int dirfd, const char *path, struct stat *out, int flags) {
  int r = NEXT(fstatat)(dirfd, path, out, flags);
  if (MAYBE_NULL(path) && *path) note('s', dirfd, path, r == 0);
  return r;
}
int fstatat64(int dirfd, const char *path, struct stat64 *out, int flags) {
  int r = NEXT(fstatat64)(dirfd, path, out, flags);
  if (MAYBE_NULL(path) && *path) note('s', dirfd, path, r == 0);
  return r;
}
int statx(int dirfd, const char *restrict path, int flags, unsigned int mask, struct statx *restrict out) {
  int r = NEXT(statx)(dirfd, path, flags, mask, out);
  if (MAYBE_NULL(path) && *path) note('s', dirfd, path, r == 0);
  return r;
}
int access(const char *path, int mode) { int r = NEXT(access)(path, mode); note('s', AT_FDCWD, path, r == 0); return r; }
int faccessat(int dirfd, const char *path, int mode, int flags) {
  int r = NEXT(faccessat)(dirfd, path, mode, flags);
  note('s', dirfd, path, r == 0);
  return r;
}
DIR *opendir(const char *path) { DIR *d = NEXT(opendir)(path); note('d', AT_FDCWD, path, d != NULL); return d; }
/* glibc's scandir opens the directory through an internal symbol no preload sees. */
int scandir(const char *path, struct dirent ***list, int (*filter)(const struct dirent *),
            int (*compare)(const struct dirent **, const struct dirent **)) {
  int r = NEXT(scandir)(path, list, filter, compare);
  note('d', AT_FDCWD, path, r >= 0);
  return r;
}
int scandir64(const char *path, struct dirent64 ***list, int (*filter)(const struct dirent64 *),
              int (*compare)(const struct dirent64 **, const struct dirent64 **)) {
  int r = NEXT(scandir64)(path, list, filter, compare);
  note('d', AT_FDCWD, path, r >= 0);
  return r;
}

/* A runtime that calls the kernel through syscall(2) (libuv does, for statx) asks the same questions. */
long syscall(long number, ...) {
  va_list ap; va_start(ap, number);
  long a = va_arg(ap, long), b = va_arg(ap, long), c = va_arg(ap, long);
  long d = va_arg(ap, long), e = va_arg(ap, long), f = va_arg(ap, long);
  va_end(ap);
  long r = RAW(number, a, b, c, d, e, f);
  if (number == SYS_statx || number == SYS_newfstatat || number == SYS_faccessat
#ifdef SYS_faccessat2
      || number == SYS_faccessat2
#endif
  ) {
    const char *path = (const char *)b;
    if (path && *path) note('s', (int)a, path, r == 0);
  } else if (number == SYS_openat) {
    int flags = (int)c;
    note(WRITES(flags) ? 'w' : ((flags & O_DIRECTORY) ? 'd' : 'o'), (int)a, (const char *)b, r >= 0);
  }
  return r;
}
