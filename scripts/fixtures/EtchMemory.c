// Opt-in, read-only time series for the exact locally built Etch process.
// No screen data, window titles, file content or memory contents are read.
#include <libproc.h>
#include <sys/resource.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    pid_t pid = (pid_t)strtol(argv[1], NULL, 10);
    int seconds = atoi(argv[2]);
    if (pid <= 0 || seconds <= 0 || seconds > 900) return 2;
    char expected[PROC_PIDPATHINFO_MAXSIZE], path[PROC_PIDPATHINFO_MAXSIZE];
    if (!realpath(argv[3], expected)) return 2;
    const char *last = strrchr(expected, '/');
    if (!last || strcmp(last, "/EtchPreview") != 0) return 2;
    struct rusage_info_v0 usage = {0};
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    uint64_t start = mach_absolute_time();
    puts("elapsed_ms,resident_bytes,footprint_bytes,cpu_ms");
    uint64_t identity = 0;
    for (;;) {
        if (proc_pidpath(pid, path, sizeof(path)) <= 0 || strcmp(path, expected) != 0)
            return identity ? 0 : 3;
        if (proc_pid_rusage(pid, RUSAGE_INFO_V0, (rusage_info_t *)&usage) != 0)
            return identity ? 0 : 4;
        if (!identity) identity = usage.ri_proc_start_abstime;
        if (identity != usage.ri_proc_start_abstime) break;
        double ms = (mach_absolute_time()-start) * (double)timebase.numer / timebase.denom / 1e6;
        double cpu = (usage.ri_user_time + usage.ri_system_time) * (double)timebase.numer / timebase.denom / 1e6;
        printf("%.2f,%llu,%llu,%.2f\n", ms, usage.ri_resident_size, usage.ri_phys_footprint, cpu);
        fflush(stdout);
        if (ms >= seconds * 1000.) break;
        usleep(100000);
    }
    return 0;
}
