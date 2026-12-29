// TEMPORARY. What macOS answers on a mount whose disk is gone.
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/attr.h>
#include <unistd.h>
static const char *e(long r) { static char b[8][8]; static int i; if (r >= 0) return "ok"; i = (i + 1) % 8; snprintf(b[i], 8, "%d", errno); return b[i]; }
static int hold(const char *path, int write) { // keeps pages of a file mapped, and reads or writes them
  int fd = open(path, O_RDWR); struct stat s; if (fd < 0 || fstat(fd, &s)) return 1;
  signal(SIGBUS, SIG_IGN);
  char *p = mmap(0, s.st_size, write ? PROT_READ | PROT_WRITE : PROT_READ | PROT_EXEC, write ? MAP_SHARED : MAP_PRIVATE, fd, 0);
  if (p == MAP_FAILED) p = mmap(0, s.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
  volatile long sum = 0; long pages = s.st_size / 16384 / 4; // three quarters stay unread
  for (;;) { for (long i = 0; i < pages; i++) { if (write) p[i * 16384]++; else sum += p[i * 16384]; } usleep(100000); }
}
int main(int c, char **v) {
  if (c > 2 && !strcmp(v[1], "read")) return hold(v[2], 0);
  if (c > 2 && !strcmp(v[1], "write")) return hold(v[2], 1);
  const char *m = v[1]; char f[1024];
  int d = open(m, O_RDONLY | O_DIRECTORY | O_NOFOLLOW); printf("open=%s", e(d));
  struct stat s; printf(" fstat=%s", e(fstat(d, &s)));
  struct timespec t[2] = { s.st_atimespec, s.st_mtimespec };
  printf(" times=%s", e(futimens(d, t)));
  printf(" full=%s", e(fcntl(d, F_FULLFSYNC)));
  printf(" fsync=%s", e(fsync(d)));
  printf(" syncvol=%s", e(sync_volume_np(m, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT)));
  snprintf(f, sizeof f, "%s/.new", m); int n = open(f, O_CREAT | O_RDWR, 0600); printf(" create=%s", e(n));
  if (n >= 0) { printf(" write=%s", e(write(n, "x", 1))); printf(" sync=%s", e(fcntl(n, F_FULLFSYNC))); close(n); unlink(f); }
  snprintf(f, sizeof f, "%s/cold", m); int k = open(f, O_RDONLY); printf(" coldopen=%s", e(k));
  if (k >= 0) { static char b[65536]; fcntl(k, F_NOCACHE, 1); printf(" cold=%s", e(pread(k, b, sizeof b, (off_t)(arc4random_uniform(400)) * 65536))); }
  struct statfs q; printf(" statfs=%s", e(statfs(m, &q))); printf(" flags=%x\n", q.f_flags);
}
