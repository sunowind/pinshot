#!/bin/bash
# Offline integration probe for Shell <-> Worker supervision and bidirectional IPC.
# Compiles a small mock Worker/harness linked against pkg/launch/worker_native.c and
# exercises cold spawn, queue coalescing, reuse, RPC, crash recovery and cleanup.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d "/tmp/pinshot-worker.XXXXXX")
tmp=$(cd "$tmp" && pwd -P)
cleanup() {
    local log tag pid
    for log in "$tmp"/*.log; do
        [[ -f "$log" ]] || continue
        while read -r tag pid; do
            if [[ "$tag" == "worker-start" && "$pid" =~ ^[0-9]+$ ]]; then
                kill -KILL "$pid" 2>/dev/null || true
            fi
        done <"$log"
    done
    rm -rf "$tmp"
}
trap cleanup EXIT

cat >"$tmp/worker_harness.c" <<'EOF'
// Offline harness for Shell/Worker supervisor. The same binary acts as Shell in
// test mode and as the mock Worker when spawned with --worker.
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define WORKER_CMD_NONE 0
#define WORKER_CMD_CAPTURE 1
#define WORKER_CMD_PIN_CLIPBOARD 2
#define WORKER_CMD_CAPTURE_FULLSCREEN 3
#define WORKER_CMD_OPEN_SETTINGS 4
#define WORKER_CMD_OPEN_SETTINGS_CONFLICT 5
#define WORKER_CMD_PREFS_SYNC 6
#define WORKER_CMD_SWITCH_COMMAND 7
#define WORKER_CMD_SHUTDOWN 8

#define CTRL_EVT_NONE 0
#define CTRL_EVT_WORKER_READY 1
#define CTRL_EVT_WORKER_EXITED 2
#define CTRL_EVT_APPLY_HOTKEYS 3
#define CTRL_EVT_SWITCH_COMMAND 4
#define CTRL_EVT_SWITCH_STANDALONE 5
#define CTRL_EVT_PREFS_SYNC 6
#define CTRL_EVT_TOAST 7
#define CTRL_EVT_QUIT 8
#define CTRL_EVT_RELAUNCH 9

int32_t pinshot_shell_ctrl_start(const uint8_t *dir, size_t dir_len);
void pinshot_shell_ctrl_stop(void);
int32_t pinshot_shell_worker_send(int32_t cmd, int32_t idle_ms);
int32_t pinshot_shell_worker_alive(void);
void pinshot_shell_worker_shutdown(int32_t timeout_ms);
int32_t pinshot_shell_ctrl_poll(void);
int32_t pinshot_shell_ctrl_arg1(void);
int32_t pinshot_shell_ctrl_arg2(void);
void pinshot_shell_ctrl_reply(int32_t code);
int32_t pinshot_worker_start(const uint8_t *dir, size_t dir_len);
int32_t pinshot_worker_poll(void);
int32_t pinshot_worker_stop_idle(void);
void pinshot_worker_stop(void);
int32_t pinshot_worker_ctrl_call(int32_t evt, int32_t arg1, int32_t arg2);

static long long now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (long long)ts.tv_sec * 1000LL + (long long)(ts.tv_nsec / 1000000LL);
}

static void fail(const char *what) {
    fprintf(stderr, "worker-self-test failed: %s (errno=%d)\n", what, errno);
    exit(1);
}

static void check(int condition, const char *what) {
    if (!condition) fail(what);
}

static void write_log(int fd, const char *buf, size_t len) {
    size_t off = 0u;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        break;
    }
}

static void log_line(const char *fmt, ...) {
    const char *path = getenv("PINSHOT_WORKER_TEST_LOG");
    if (path == NULL || path[0] == '\0') return;
    char body[256];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(body, sizeof(body), fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    size_t len = (size_t)n < sizeof(body) - 1u ? (size_t)n : sizeof(body) - 1u;
    body[len++] = '\n';
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return;
    write_log(fd, body, len);
    close(fd);
}

static size_t read_log(const char *path, char *buf, size_t cap) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        buf[0] = '\0';
        return 0u;
    }
    size_t used = 0u;
    while (used + 1u < cap) {
        ssize_t n = read(fd, buf + used, cap - 1u - used);
        if (n > 0) {
            used += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        break;
    }
    close(fd);
    buf[used] = '\0';
    return used;
}

static int log_contains(const char *path, const char *needle) {
    char buf[65536];
    read_log(path, buf, sizeof(buf));
    return strstr(buf, needle) != NULL;
}

static int count_lines_prefix(const char *path, const char *prefix) {
    char buf[65536];
    read_log(path, buf, sizeof(buf));
    size_t plen = strlen(prefix);
    int count = 0;
    const char *p = buf;
    while (*p != '\0') {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        if (len >= plen && memcmp(p, prefix, plen) == 0) count += 1;
        if (nl == NULL) break;
        p = nl + 1;
    }
    return count;
}

static pid_t last_start_pid(const char *path) {
    char buf[65536];
    read_log(path, buf, sizeof(buf));
    pid_t last = -1;
    const char *p = buf;
    while (*p != '\0') {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        if (len > 13u && memcmp(p, "worker-start ", 13u) == 0) {
            char line[64];
            size_t copy = len < sizeof(line) - 1u ? len : sizeof(line) - 1u;
            memcpy(line, p, copy);
            line[copy] = '\0';
            int pid = 0;
            if (sscanf(line, "worker-start %d", &pid) == 1 && pid > 0) {
                last = (pid_t)pid;
            }
        }
        if (nl == NULL) break;
        p = nl + 1;
    }
    return last;
}

static int collect_cmds(const char *path, pid_t pid, int *out, size_t cap) {
    char buf[65536];
    read_log(path, buf, sizeof(buf));
    int total = 0;
    const char *p = buf;
    while (*p != '\0') {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        if (len > 4u && memcmp(p, "cmd ", 4u) == 0) {
            char line[64];
            size_t copy = len < sizeof(line) - 1u ? len : sizeof(line) - 1u;
            memcpy(line, p, copy);
            line[copy] = '\0';
            int logged_pid = 0;
            int cmd = 0;
            if (sscanf(line, "cmd %d %d", &logged_pid, &cmd) == 2 &&
                logged_pid == (int)pid) {
                if ((size_t)total < cap) out[total] = cmd;
                total += 1;
            }
        }
        if (nl == NULL) break;
        p = nl + 1;
    }
    return total;
}

static int file_exists(const char *path) {
    struct stat st;
    return lstat(path, &st) == 0;
}

static void make_case(const char *root, const char *name, char *dir_out, size_t dir_cap,
                      char *log_out, size_t log_cap) {
    int n = snprintf(dir_out, dir_cap, "%s/%s", root, name);
    check(n > 0 && (size_t)n < dir_cap, "case directory path");
    if (mkdir(dir_out, 0700) != 0 && errno != EEXIST) fail("mkdir case directory");
    n = snprintf(log_out, log_cap, "%s/%s.log", root, name);
    check(n > 0 && (size_t)n < log_cap, "case log path");
    (void)unlink(log_out);
    check(setenv("PINSHOT_WORKER_TEST_LOG", log_out, 1) == 0, "setenv log path");
}

static int run_worker_mode(const char *dir_arg, int idle_ms) {
    log_line("worker-start %d", (int)getpid());
    char dir_buf[PATH_MAX];
    const uint8_t *dir = NULL;
    size_t dir_len = 0u;
    if (dir_arg != NULL) {
        strlcpy(dir_buf, dir_arg, sizeof(dir_buf));
        dir = (const uint8_t *)dir_buf;
        dir_len = strlen(dir_buf);
    }
    int32_t started = pinshot_worker_start(dir, dir_len);
    if (started != 1) {
        log_line("worker-start-failed %d", (int)started);
        return 10;
    }
    log_line("worker-ready %d", (int)getpid());
    long long last_activity = now_ms();
    for (;;) {
        int cmd = pinshot_worker_poll();
        long long now = now_ms();
        if (cmd > 0) {
            last_activity = now;
            log_line("cmd %d %d", (int)getpid(), cmd);
            if (cmd == WORKER_CMD_SHUTDOWN) {
                log_line("shutdown %d", (int)getpid());
                pinshot_worker_stop();
                return 0;
            }
            if (cmd == WORKER_CMD_SWITCH_COMMAND) {
                int r1 = pinshot_worker_ctrl_call(CTRL_EVT_APPLY_HOTKEYS, 123, 456);
                log_line("rpc-apply %d", r1);
                int r2 = pinshot_worker_ctrl_call(CTRL_EVT_TOAST, 7, 0);
                log_line("rpc-toast %d", r2);
                int r3 = pinshot_worker_ctrl_call(CTRL_EVT_PREFS_SYNC, 0, 0);
                log_line("rpc-prefs %d", r3);
                last_activity = now_ms();
            }
            continue;
        }
        if (idle_ms > 0 && now - last_activity >= (long long)idle_ms) {
            if (pinshot_worker_stop_idle() == 1) {
                log_line("idle-exit %d", (int)getpid());
                return 0;
            }
        }
        usleep(2000);
    }
}

static void test_cold_spawn_and_queue(const char *root) {
    char dir[PATH_MAX];
    char log[PATH_MAX];
    make_case(root, "test1", dir, sizeof(dir), log, sizeof(log));
    check(pinshot_shell_ctrl_start((const uint8_t *)dir, strlen(dir)) == 1, "t1 ctrl start");
    check(pinshot_shell_worker_send(WORKER_CMD_CAPTURE, 10000) == 1, "t1 capture queued");
    check(pinshot_shell_worker_send(WORKER_CMD_CAPTURE, 10000) == 1, "t1 duplicate capture queued");
    check(pinshot_shell_worker_send(WORKER_CMD_PIN_CLIPBOARD, 10000) == 1, "t1 pin queued");

    int saw_ready = 0;
    int cmds[8];
    int ncmd = 0;
    pid_t pid = -1;
    long long end = now_ms() + 4000;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt == CTRL_EVT_WORKER_READY) saw_ready = 1;
        if (evt >= CTRL_EVT_APPLY_HOTKEYS) pinshot_shell_ctrl_reply(0);
        pid = last_start_pid(log);
        if (pid > 0) {
            ncmd = collect_cmds(log, pid, cmds, 8u);
            if (saw_ready && ncmd >= 2) break;
        }
        usleep(2000);
    }
    check(saw_ready, "t1 WORKER_READY surfaced");
    check(pid > 0, "t1 worker started");
    check(count_lines_prefix(log, "worker-start ") == 1, "t1 one worker spawn");
    check(ncmd == 2 && cmds[0] == WORKER_CMD_CAPTURE && cmds[1] == WORKER_CMD_PIN_CLIPBOARD,
          "t1 coalesced ordered commands");

    end = now_ms() + 120;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt >= CTRL_EVT_APPLY_HOTKEYS) pinshot_shell_ctrl_reply(0);
        usleep(2000);
    }
    check(collect_cmds(log, pid, cmds, 8u) == 2, "t1 duplicate capture dropped");
    check(pinshot_shell_worker_alive() == 1, "t1 worker alive");
    pinshot_shell_worker_shutdown(2000);
    pinshot_shell_ctrl_stop();
}

static void test_alive_reuse(const char *root) {
    char dir[PATH_MAX];
    char log[PATH_MAX];
    make_case(root, "test2", dir, sizeof(dir), log, sizeof(log));
    check(pinshot_shell_ctrl_start((const uint8_t *)dir, strlen(dir)) == 1, "t2 ctrl start");
    check(pinshot_shell_worker_send(WORKER_CMD_CAPTURE, 10000) == 1, "t2 initial capture");

    int saw_ready = 0;
    pid_t pid = -1;
    long long end = now_ms() + 4000;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt == CTRL_EVT_WORKER_READY) saw_ready = 1;
        if (evt >= CTRL_EVT_APPLY_HOTKEYS) pinshot_shell_ctrl_reply(0);
        pid = last_start_pid(log);
        if (saw_ready && pid > 0) break;
        usleep(2000);
    }
    check(saw_ready && pid > 0, "t2 worker ready");

    check(pinshot_shell_worker_send(WORKER_CMD_OPEN_SETTINGS, 10000) == 1,
          "t2 OPEN_SETTINGS sent to live worker");
    int cmds[8];
    int ncmd = 0;
    end = now_ms() + 3000;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt >= CTRL_EVT_APPLY_HOTKEYS) pinshot_shell_ctrl_reply(0);
        ncmd = collect_cmds(log, pid, cmds, 8u);
        if (ncmd >= 2) break;
        usleep(2000);
    }
    check(ncmd == 2 && cmds[0] == WORKER_CMD_CAPTURE && cmds[1] == WORKER_CMD_OPEN_SETTINGS,
          "t2 same worker handled OPEN_SETTINGS");
    check(count_lines_prefix(log, "worker-start ") == 1, "t2 no second spawn");
    check(last_start_pid(log) == pid, "t2 worker pid unchanged");
    pinshot_shell_worker_shutdown(2000);
    pinshot_shell_ctrl_stop();
}

static void test_bidirectional_rpc(const char *root) {
    char dir[PATH_MAX];
    char log[PATH_MAX];
    make_case(root, "test3", dir, sizeof(dir), log, sizeof(log));
    check(pinshot_shell_ctrl_start((const uint8_t *)dir, strlen(dir)) == 1, "t3 ctrl start");
    check(pinshot_shell_worker_send(WORKER_CMD_CAPTURE, 10000) == 1, "t3 initial capture");

    int saw_ready = 0;
    pid_t pid = -1;
    long long end = now_ms() + 4000;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt == CTRL_EVT_WORKER_READY) saw_ready = 1;
        if (evt >= CTRL_EVT_APPLY_HOTKEYS) pinshot_shell_ctrl_reply(0);
        pid = last_start_pid(log);
        if (saw_ready && pid > 0) break;
        usleep(2000);
    }
    check(saw_ready && pid > 0, "t3 worker ready");
    check(pinshot_shell_worker_send(WORKER_CMD_SWITCH_COMMAND, 10000) == 1,
          "t3 switch command sent to live worker");

    int saw_apply = 0;
    int saw_toast = 0;
    int saw_prefs = 0;
    end = now_ms() + 6000;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt == CTRL_EVT_WORKER_READY) saw_ready = 1;
        if (evt == CTRL_EVT_APPLY_HOTKEYS) {
            check(pinshot_shell_ctrl_arg1() == 123 && pinshot_shell_ctrl_arg2() == 456,
                  "t3 APPLY_HOTKEYS args");
            saw_apply = 1;
            pinshot_shell_ctrl_reply(3);
        } else if (evt == CTRL_EVT_TOAST) {
            check(pinshot_shell_ctrl_arg1() == 7 && pinshot_shell_ctrl_arg2() == 0,
                  "t3 TOAST args");
            saw_toast = 1;
            pinshot_shell_ctrl_reply(1);
        } else if (evt == CTRL_EVT_PREFS_SYNC) {
            check(pinshot_shell_ctrl_arg1() == 0 && pinshot_shell_ctrl_arg2() == 0,
                  "t3 PREFS_SYNC args");
            saw_prefs = 1;
            pinshot_shell_ctrl_reply(1);
        } else if (evt == CTRL_EVT_WORKER_EXITED) {
            fail("t3 unexpected worker exit");
        }
        if (saw_ready && saw_apply && saw_toast && saw_prefs &&
            log_contains(log, "rpc-apply 3") &&
            log_contains(log, "rpc-toast 1") &&
            log_contains(log, "rpc-prefs 1")) {
            break;
        }
        if (evt == CTRL_EVT_NONE) usleep(2000);
    }
    check(saw_ready, "t3 READY seen");
    check(saw_apply, "t3 APPLY_HOTKEYS surfaced");
    check(saw_toast, "t3 TOAST surfaced");
    check(saw_prefs, "t3 PREFS_SYNC surfaced");
    check(log_contains(log, "rpc-apply 3"), "t3 worker received conflict reply");
    check(log_contains(log, "rpc-toast 1"), "t3 worker received toast ack");
    check(log_contains(log, "rpc-prefs 1"), "t3 worker received prefs ack");
    pinshot_shell_worker_shutdown(2000);
    pinshot_shell_ctrl_stop();
}

static void test_crash_recovery(const char *root) {
    char dir[PATH_MAX];
    char log[PATH_MAX];
    make_case(root, "test4", dir, sizeof(dir), log, sizeof(log));
    check(pinshot_shell_ctrl_start((const uint8_t *)dir, strlen(dir)) == 1, "t4 ctrl start");
    check(pinshot_shell_worker_send(WORKER_CMD_CAPTURE, 10000) == 1, "t4 initial capture");

    int saw_ready = 0;
    pid_t pid1 = -1;
    long long end = now_ms() + 4000;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt == CTRL_EVT_WORKER_READY) saw_ready = 1;
        if (evt >= CTRL_EVT_APPLY_HOTKEYS) pinshot_shell_ctrl_reply(0);
        pid1 = last_start_pid(log);
        if (saw_ready && pid1 > 0) break;
        usleep(2000);
    }
    check(saw_ready && pid1 > 0, "t4 initial worker ready");
    check(pinshot_shell_worker_alive() == 1, "t4 alive before kill");
    check(kill(pid1, SIGKILL) == 0, "t4 kill worker");

    int saw_exited = 0;
    end = now_ms() + 3000;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt == CTRL_EVT_WORKER_EXITED) {
            saw_exited = 1;
            break;
        }
        if (evt >= CTRL_EVT_APPLY_HOTKEYS) pinshot_shell_ctrl_reply(0);
        usleep(2000);
    }
    check(saw_exited, "t4 WORKER_EXITED surfaced");
    check(pinshot_shell_worker_alive() == 0, "t4 worker dead after crash");

    check(pinshot_shell_worker_send(WORKER_CMD_CAPTURE, 10000) == 1,
          "t4 respawn command accepted");
    int ready2 = 0;
    pid_t pid2 = -1;
    int cmds[8];
    int ncmd = 0;
    end = now_ms() + 4000;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt == CTRL_EVT_WORKER_READY) ready2 = 1;
        if (evt >= CTRL_EVT_APPLY_HOTKEYS) pinshot_shell_ctrl_reply(0);
        pid_t last = last_start_pid(log);
        if (last > 0 && last != pid1) {
            pid2 = last;
            ncmd = collect_cmds(log, pid2, cmds, 8u);
            if (ready2 && ncmd >= 1) break;
        }
        usleep(2000);
    }
    check(count_lines_prefix(log, "worker-start ") == 2, "t4 exactly one replacement spawn");
    check(pid2 > 0 && pid2 != pid1, "t4 brand-new worker pid");
    check(ready2 && ncmd == 1 && cmds[0] == WORKER_CMD_CAPTURE,
          "t4 replacement handled capture");
    pinshot_shell_worker_shutdown(2000);
    pinshot_shell_ctrl_stop();
}

static void test_graceful_shutdown_and_cleanup(const char *root) {
    char dir[PATH_MAX];
    char log[PATH_MAX];
    make_case(root, "test5", dir, sizeof(dir), log, sizeof(log));
    char worker_sock[PATH_MAX];
    char ctrl_sock[PATH_MAX];
    check(snprintf(worker_sock, sizeof(worker_sock), "%s/worker.sock", dir) > 0, "t5 worker path");
    check(snprintf(ctrl_sock, sizeof(ctrl_sock), "%s/ctrl.sock", dir) > 0, "t5 ctrl path");
    check(pinshot_shell_ctrl_start((const uint8_t *)dir, strlen(dir)) == 1, "t5 ctrl start");
    check(pinshot_shell_worker_send(WORKER_CMD_CAPTURE, 10000) == 1, "t5 initial capture");

    int saw_ready = 0;
    pid_t pid = -1;
    long long end = now_ms() + 4000;
    while (now_ms() < end) {
        int evt = pinshot_shell_ctrl_poll();
        if (evt == CTRL_EVT_WORKER_READY) saw_ready = 1;
        if (evt >= CTRL_EVT_APPLY_HOTKEYS) pinshot_shell_ctrl_reply(0);
        pid = last_start_pid(log);
        if (saw_ready && pid > 0) break;
        usleep(2000);
    }
    check(saw_ready && pid > 0, "t5 worker ready");
    check(file_exists(worker_sock), "t5 worker.sock exists");
    check(file_exists(ctrl_sock), "t5 ctrl.sock exists");

    pinshot_shell_worker_shutdown(1000);
    check(pinshot_shell_worker_alive() == 0, "t5 worker exited cleanly");
    check(log_contains(log, "shutdown "), "t5 worker received SHUTDOWN");
    check(!file_exists(worker_sock), "t5 worker.sock removed on exit");

    check(pinshot_shell_worker_send(WORKER_CMD_SHUTDOWN, 10000) == 0,
          "t5 shutdown without worker is a no-op");
    check(pinshot_shell_worker_send(WORKER_CMD_PREFS_SYNC, 10000) == 0,
          "t5 prefs sync without worker is a no-op");
    check(pinshot_shell_worker_send(WORKER_CMD_SWITCH_COMMAND, 10000) == 0,
          "t5 switch without worker is a no-op");
    check(count_lines_prefix(log, "worker-start ") == 1, "t5 no worker spawned for no-op commands");

    pinshot_shell_ctrl_stop();
    check(!file_exists(ctrl_sock), "t5 ctrl.sock removed on stop");
    pinshot_shell_ctrl_stop();
    pinshot_shell_worker_shutdown(10);
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "--worker") == 0) {
        const char *dir_arg = NULL;
        int idle_ms = 20000;
        for (int i = 2; i < argc; i++) {
            if (strcmp(argv[i], "--worker-dir") == 0 && i + 1 < argc) {
                dir_arg = argv[++i];
            } else if (strcmp(argv[i], "--idle-ms") == 0 && i + 1 < argc) {
                idle_ms = atoi(argv[++i]);
            } else {
                fprintf(stderr, "unknown worker argument: %s\n", argv[i]);
                return 64;
            }
        }
        return run_worker_mode(dir_arg, idle_ms);
    }
    if (argc != 2) {
        fprintf(stderr, "usage: %s <rootdir>\n", argv[0]);
        return 2;
    }
    const char *root = argv[1];
    test_cold_spawn_and_queue(root);
    test_alive_reuse(root);
    test_bidirectional_rpc(root);
    test_crash_recovery(root);
    test_graceful_shutdown_and_cleanup(root);
    puts("ok: cold spawn queue, alive reuse, bidirectional RPC, crash recovery, graceful cleanup");
    return 0;
}
EOF

bin="$tmp/worker_harness"
xcrun clang -Wall -Wextra -Werror "$root/pkg/launch/worker_native.c" "$tmp/worker_harness.c" -o "$bin"
"$bin" "$tmp"
