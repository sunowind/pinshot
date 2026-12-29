// Sample a single macOS process. CPU is expressed as percent of one core.
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

static int sample(pid_t pid, struct rusage_info_v2 *out) {
    if (proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)out) == 0) return 1;
    perror("proc_pid_rusage");
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2 || atoi(argv[1]) <= 0) {
        fprintf(stderr, "usage: measure PID\n");
        return 2;
    }
    pid_t pid = atoi(argv[1]);
    mach_timebase_info_data_t scale;
    mach_timebase_info(&scale);
    struct rusage_info_v2 prev, now;
    if (!sample(pid, &prev)) return 1;
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    puts("sample,footprint_MiB,rss_MiB,cpu_percent");
    for (int i = 1; i <= 5; ++i) {
        sleep(1);
        if (!sample(pid, &now) || now.ri_proc_start_abstime != prev.ri_proc_start_abstime) return 1;
        uint64_t end = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        uint64_t ticks = (now.ri_user_time - prev.ri_user_time) + (now.ri_system_time - prev.ri_system_time);
        double cpu_ns = (double)ticks * scale.numer / scale.denom;
        printf("%d,%.2f,%.2f,%.2f\n", i, now.ri_phys_footprint / 1048576.0,
               now.ri_resident_size / 1048576.0, 100.0 * cpu_ns / (end - start));
        prev = now;
        start = end;
    }
    return 0;
}
