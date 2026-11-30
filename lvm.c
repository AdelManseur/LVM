// simple_stress.c - randomly creates, appends to and deletes files.
// Creating/editing only happens while simple_monitor.sh is running.
// Build: gcc -o simple_stress simple_stress.c
// Run:   ./simple_stress /mnt/lvtest [max_size_MB]

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#define SLOTS 100   // files are named f0 ... f99
#define PIDFILE "/tmp/lv_monitor.pid"

// returns 1 if simple_monitor.sh is alive, 0 otherwise
int monitor_running(void)
{
    FILE *f = fopen(PIDFILE, "r");
    if (!f) return 0;                       // never started, or exited cleanly
    int pid = 0;
    int ok = fscanf(f, "%d", &pid);
    fclose(f);
    if (ok != 1 || pid <= 0) return 0;
    // kill(pid, 0) only checks the process exists (EPERM = exists, but is root's)
    return kill(pid, 0) == 0 || errno == EPERM;
}

// write `size` bytes of junk to an open file; returns 0 on success
int write_junk(FILE *f, long size)
{
    char buf[4096] = {0};
    for (long done = 0; done < size; done += sizeof buf)
        if (fwrite(buf, 1, sizeof buf, f) != sizeof buf)
            return -1;
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        printf("Usage: %s <dir> [max_size_MB]\n", argv[0]);
        return 1;
    }
    long max = (argc > 2 ? atol(argv[2]) : 50) * 1024 * 1024;
    srand(time(NULL));

    while (1) {
        char path[512];
        snprintf(path, sizeof path, "%s/f%d", argv[1], rand() % SLOTS);
        long size = 4096 + rand() % max;
        int exists = (access(path, F_OK) == 0);

        // deleting is always allowed; creating/editing needs the monitor
        if (exists && rand() % 2) {
            remove(path);
            printf("delete %s\n", path);
            continue;
        }
        if (!monitor_running()) {
            printf("monitor is not running - waiting (no create/edit)\n");
            sleep(2);
            continue;
        }

        FILE *f;
        if (!exists) {
            f = fopen(path, "w");
            printf("create %s (%ld bytes)\n", path, size);
        } else {
            f = fopen(path, "a");
            printf("edit   %s (+%ld bytes)\n", path, size);
        }

        if (!f || write_junk(f, size) != 0 || fclose(f) != 0) {
            printf("write failed (disk full?) - waiting for the LV to grow\n");
            sleep(3);
        }
        usleep(200000);
    }
}
