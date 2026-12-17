// lvm.c - two threads fill/empty an LVM volume with Poisson-timed events.
//   Thread 1: create + append files   Thread 2: delete files
//   A mutex per file name keeps the two threads from touching the same file together
// Build: gcc -Wall -pthread -o lvm lvm.c -lm
// Run:   ./lvm <dir> [max_size_MB]     (default 50)

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <errno.h>
#include <time.h>
#include <math.h>
#include <pthread.h>

#define PID_FILE      "/tmp/lv_monitor.pid"
#define SLOTS         100      // file names f0..f99 (changeable)
#define MIN_KB        4        // smallest write: 4 KB (changeable)
#define WRITE_MEAN_US 200000   // writer: average 200 ms between events (changeable)
#define DEL_MEAN_US   300000   // deleter: average 300 ms between events (changeable)

const char *dir;               // target directory (shared, read-only)
long max_kb;                   // biggest write in KB (shared, read-only)
pthread_mutex_t lock[SLOTS];   // one mutex per file name: a file is never
                               // written and deleted at the same moment

// Poisson process: the gap between events is exponentially distributed.
// gap = -mean * ln(U), with U random in (0,1]. 'seed' is per-thread.
void poisson_sleep(long mean_us, unsigned *seed) {
    double u = (rand_r(seed) + 1.0) / ((double)RAND_MAX + 1.0);
    usleep((useconds_t)(-mean_us * log(u)));
}

// Returns 1 if the monitor is running, 0 otherwise.
int monitor_alive(void) {
    FILE *f = fopen(PID_FILE, "r");
    if (!f) return 0;
    int pid = 0;
    int ok = fscanf(f, "%d", &pid);
    fclose(f);
    if (ok != 1 || pid <= 0) return 0;
    if (kill(pid, 0) == 0) return 1;     // process exists
    return errno == EPERM;               // exists but owned by root -> alive
}

// Writes 'kb' KB to 'path' (mode "wb" = create, "ab" = append).
// Returns 0 on success, -1 on failure (e.g. disk full).
int write_data(const char *path, const char *mode, long kb) {
    char buf[1024];
    memset(buf, 'x', sizeof(buf));
    FILE *f = fopen(path, mode);
    if (!f) return -1;
    for (long i = 0; i < kb; i++) {
        if (fwrite(buf, 1, sizeof(buf), f) != sizeof(buf)) {
            fclose(f);
            return -1;
        }
    }
    if (fclose(f) != 0) return -1;       // data is flushed here, can fail too
    return 0;
}

// THREAD 1: create new files or append to existing ones.
void *writer(void *arg) {
    (void)arg;
    unsigned seed = time(NULL);
    while (1) {
        poisson_sleep(WRITE_MEAN_US, &seed);
        if (!monitor_alive()) {
            printf("monitor is not running - waiting\n");
            fflush(stdout);
            sleep(2);
            continue;
        }
        int n = rand_r(&seed) % SLOTS;
        char path[512];
        snprintf(path, sizeof(path), "%s/f%d", dir, n);
        long kb = MIN_KB + rand_r(&seed) % (max_kb - MIN_KB + 1);

        pthread_mutex_lock(&lock[n]);    // nobody can delete this file now
        int exists = (access(path, F_OK) == 0);
        int ok = (write_data(path, exists ? "ab" : "wb", kb) == 0);
        pthread_mutex_unlock(&lock[n]);

        if (ok) {
            printf("%s %s (%ld KB)\n", exists ? "edit" : "create", path, kb);
        } else {
            printf("write failed (disk full?) on %s - waiting 3s\n", path);
            fflush(stdout);
            sleep(3);                    // give the LV time to grow (lock is free)
        }
        fflush(stdout);
    }
    return NULL;
}

// THREAD 2: delete random files (always allowed, no monitor check).
void *deleter(void *arg) {
    (void)arg;
    unsigned seed = time(NULL) + 1;      // different seed than the writer
    while (1) {
        poisson_sleep(DEL_MEAN_US, &seed);
        int n = rand_r(&seed) % SLOTS;
        char path[512];
        snprintf(path, sizeof(path), "%s/f%d", dir, n);

        pthread_mutex_lock(&lock[n]);    // wait if the writer is using this file
        int gone = (unlink(path) == 0);  // succeeds only if the file existed
        pthread_mutex_unlock(&lock[n]);

        if (gone) {
            printf("delete %s\n", path);
            fflush(stdout);
        }
    }
    return NULL;
}

int main(int argc, char *argv[]) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <dir> [max_size_MB]\n", argv[0]);
        return 1;
    }
    dir = argv[1];
    long max_mb = (argc > 2) ? atol(argv[2]) : 50;
    if (max_mb < 1) max_mb = 50;
    max_kb = max_mb * 1024;

    for (int i = 0; i < SLOTS; i++)
        pthread_mutex_init(&lock[i], NULL);

    pthread_t t1, t2;
    pthread_create(&t1, NULL, writer, NULL);
    pthread_create(&t2, NULL, deleter, NULL);
    pthread_join(t1, NULL);              // threads never end; Ctrl+C stops all
    pthread_join(t2, NULL);
    return 0;
}
