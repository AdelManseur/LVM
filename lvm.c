/*
 * lv_stress.c - randomly creates, edits and deletes files on a mounted LV.
 *
 * Build:  gcc -O2 -Wall -o lv_stress lv_stress.c
 * Run:    ./lv_stress /mnt/lvtest [max_file_MB] [delay_ms]
 *
 * Defaults: max_file_MB = 100, delay_ms = 200
 * Stop with Ctrl+C (the files it created are removed on exit unless KEEP=1).
 *
 * Creates are weighted higher than deletes so the volume slowly fills up,
 * which lets monitor_lv.sh trigger an extension. If the disk is full
 * (ENOSPC) the program waits and retries instead of crashing, giving the
 * monitor time to grow the LV.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define MAX_FILES 8192
#define BUF_SIZE  (64 * 1024)

static char *names[MAX_FILES];
static int   count = 0;
static unsigned long next_id = 0;
static volatile sig_atomic_t running = 1;

static const char *dir;
static uint64_t max_bytes;
static unsigned delay_ms;

static void on_signal(int sig) { (void)sig; running = 0; }

static uint64_t rnd_range(uint64_t lo, uint64_t hi)
{
    /* inclusive range, combines two rand() calls for >31 bits */
    uint64_t r = ((uint64_t)rand() << 31) ^ (uint64_t)rand();
    return lo + r % (hi - lo + 1);
}

static void msleep(unsigned ms)
{
    struct timespec ts = { ms / 1000, (long)(ms % 1000) * 1000000L };
    nanosleep(&ts, NULL);
}

/* Write `size` random bytes at the current offset. Returns 0 or -1 (errno set). */
static int write_random(int fd, uint64_t size)
{
    static char buf[BUF_SIZE];
    for (size_t i = 0; i < sizeof buf; i++)
        buf[i] = (char)rand();

    while (size > 0 && running) {
        size_t chunk = size < sizeof buf ? (size_t)size : sizeof buf;
        ssize_t n = write(fd, buf, chunk);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        size -= (uint64_t)n;
    }
    return 0;
}

static void remove_at(int idx)
{
    unlink(names[idx]);
    free(names[idx]);
    names[idx] = names[--count];
}

static void do_create(void)
{
    if (count >= MAX_FILES) return;

    char path[4096];
    snprintf(path, sizeof path, "%s/file_%06lu.dat", dir, next_id++);
    uint64_t size = rnd_range(1024, max_bytes);

    int fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0644);
    if (fd < 0) { perror("open(create)"); return; }

    if (write_random(fd, size) < 0) {
        int e = errno;
        fprintf(stderr, "[create] %s failed: %s - waiting for space\n",
                path, strerror(e));
        close(fd);
        unlink(path);
        if (e == ENOSPC) msleep(3000);
        return;
    }
    fsync(fd);
    close(fd);

    names[count++] = strdup(path);
    printf("[create] %s  %llu bytes\n", path, (unsigned long long)size);
}

static void do_edit(void)
{
    if (count == 0) return;
    int idx = (int)rnd_range(0, (uint64_t)count - 1);

    int fd = open(names[idx], O_RDWR);
    if (fd < 0) { perror("open(edit)"); return; }

    struct stat st;
    if (fstat(fd, &st) < 0) { close(fd); return; }
    uint64_t cur = (uint64_t)st.st_size;

    int mode = (int)rnd_range(0, 2);
    uint64_t len = rnd_range(1024, max_bytes / 2 + 1024);
    int rc = 0;
    const char *what;

    if (mode == 0) {                       /* append */
        what = "append";
        lseek(fd, 0, SEEK_END);
        rc = write_random(fd, len);
    } else if (mode == 1) {                /* overwrite in the middle */
        what = "overwrite";
        off_t off = (off_t)(cur ? rnd_range(0, cur - 1) : 0);
        lseek(fd, off, SEEK_SET);
        rc = write_random(fd, len);
    } else {                               /* truncate */
        what = "truncate";
        uint64_t newsz = cur ? rnd_range(0, cur) : 0;
        rc = ftruncate(fd, (off_t)newsz);
        len = newsz;
    }

    if (rc < 0)
        fprintf(stderr, "[edit] %s %s failed: %s\n", what, names[idx], strerror(errno));
    else {
        fsync(fd);
        printf("[edit]   %s  %s  %llu bytes\n", names[idx], what, (unsigned long long)len);
    }
    close(fd);
    if (rc < 0 && errno == ENOSPC) msleep(3000);
}

static void do_delete(void)
{
    if (count == 0) return;
    int idx = (int)rnd_range(0, (uint64_t)count - 1);
    printf("[delete] %s\n", names[idx]);
    remove_at(idx);
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <mount_dir> [max_file_MB=100] [delay_ms=200]\n", argv[0]);
        return 1;
    }
    dir      = argv[1];
    max_bytes = (uint64_t)(argc > 2 ? atoi(argv[2]) : 100) * 1024 * 1024;
    delay_ms = argc > 3 ? (unsigned)atoi(argv[3]) : 200;
    if (max_bytes < 2048) max_bytes = 2048;

    struct stat st;
    if (stat(dir, &st) < 0 || !S_ISDIR(st.st_mode)) {
        fprintf(stderr, "%s is not a directory\n", dir);
        return 1;
    }

    srand((unsigned)time(NULL) ^ (unsigned)getpid());
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);

    printf("Working in %s (max file %llu MB, delay %u ms). Ctrl+C to stop.\n",
           dir, (unsigned long long)(max_bytes >> 20), delay_ms);

    while (running) {
        int r = (int)rnd_range(0, 99);
        if      (r < 50) do_create();   /* 50% */
        else if (r < 80) do_edit();     /* 30% */
        else             do_delete();   /* 20% */
        msleep(delay_ms);
    }

    printf("\nStopping. %d files tracked.\n", count);
    if (!getenv("KEEP")) {
        printf("Cleaning up (set KEEP=1 to leave files in place)...\n");
        while (count > 0) remove_at(count - 1);
    }
    return 0;
}

