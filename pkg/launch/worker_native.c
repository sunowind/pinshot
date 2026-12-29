// Pinshot Shell/Worker supervisor and bidirectional IPC bridge.
// Shell owns ctrl.sock and supervises one Worker process; Worker owns worker.sock.
// Both sockets live in the same private per-user directory as launch.sock and both
// ends verify peer UID plus resolved executable path. Only small integer commands
// and control event codes cross the sockets; no pixels, clipboard bytes, paths or
// user text are ever written to them.

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/ucred.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

typedef void (*PinshotWakeupFn)(void);

#define PINSHOT_WORKER_CMD_NONE 0
#define PINSHOT_WORKER_CMD_CAPTURE 1
#define PINSHOT_WORKER_CMD_PIN_CLIPBOARD 2
#define PINSHOT_WORKER_CMD_CAPTURE_FULLSCREEN 3
#define PINSHOT_WORKER_CMD_OPEN_SETTINGS 4
#define PINSHOT_WORKER_CMD_OPEN_SETTINGS_CONFLICT 5
#define PINSHOT_WORKER_CMD_PREFS_SYNC 6
#define PINSHOT_WORKER_CMD_SWITCH_COMMAND 7
#define PINSHOT_WORKER_CMD_SHUTDOWN 8
#define PINSHOT_WORKER_CMD_OPEN_ABOUT 9

#define PINSHOT_CTRL_EVT_NONE 0
#define PINSHOT_CTRL_EVT_WORKER_READY 1
#define PINSHOT_CTRL_EVT_WORKER_EXITED 2
#define PINSHOT_CTRL_EVT_APPLY_HOTKEYS 3
#define PINSHOT_CTRL_EVT_SWITCH_COMMAND 4
#define PINSHOT_CTRL_EVT_SWITCH_STANDALONE 5
#define PINSHOT_CTRL_EVT_PREFS_SYNC 6
#define PINSHOT_CTRL_EVT_TOAST 7
#define PINSHOT_CTRL_EVT_QUIT 8
#define PINSHOT_CTRL_EVT_RELAUNCH 9

#define PS_ERR_ARGS (-1)
#define PS_ERR_SETUP (-2)
#define PS_ERR_REJECTED (-3)
#define PS_ERR_TIMEOUT (-4)
#define PS_ERR_PATH (-5)

#define PS_MAX_CONNS 16u
#define PS_ACCEPT_BATCH 8u
#define PS_LINE_CAP 128u
#define PS_QUEUE_CAP 16u
#define PS_EVENT_CAP 32u
#define PS_READ_TIMEOUT_MS 2000LL
#define PS_CMD_TIMEOUT_MS 1500LL
#define PS_CTRL_CALL_TIMEOUT_MS 2000LL
#define PS_DEFAULT_IDLE_MS 2000

#define CONN_FREE 0
#define CONN_READING 1
#define CONN_QUEUED 2
#define CONN_SURFACED 3

typedef struct Conn {
    int fd;
    int state;
    size_t len;
    char buf[PS_LINE_CAP];
    long long deadline_ms;
} Conn;

typedef struct PendingCmd {
    int cmds[PS_QUEUE_CAP];
    size_t head;
    size_t tail;
    size_t count;
} PendingCmd;

typedef struct CtrlEvent {
    int evt;
    int32_t arg1;
    int32_t arg2;
    int conn;
} CtrlEvent;

typedef struct ShellState {
    int running;
    int listen_fd;
    dev_t sock_dev;
    ino_t sock_ino;
    char dir_path[PATH_MAX];
    char ctrl_sock_path[PATH_MAX];
    char worker_sock_path[PATH_MAX];
    int custom_dir;
    Conn conns[PS_MAX_CONNS];
    PendingCmd pending;
    pid_t worker_pid;
    int worker_ready;
    CtrlEvent events[PS_EVENT_CAP];
    size_t ehead;
    size_t etail;
    size_t ecount;
    int surfaced_evt;
    int32_t surfaced_arg1;
    int32_t surfaced_arg2;
    int surfaced_conn;
    int awaiting_reply;
} ShellState;

typedef struct WorkerState {
    int running;
    int listen_fd;
    dev_t sock_dev;
    ino_t sock_ino;
    char dir_path[PATH_MAX];
    char worker_sock_path[PATH_MAX];
    char ctrl_sock_path[PATH_MAX];
    Conn conns[PS_MAX_CONNS];
    int queue[PS_QUEUE_CAP];
    size_t qhead;
    size_t qtail;
    size_t qcount;
} WorkerState;

typedef struct WatchCancelCtx {
    int fd;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int closed;
} WatchCancelCtx;

typedef struct Watch {
    dispatch_source_t src;
    WatchCancelCtx *ctx;
    PinshotWakeupFn wakeup;
    atomic_int suspended;
    atomic_int fired;
    int is_proc;
    int active;
} Watch;

static ShellState g_shell;
static WorkerState g_worker;
static Watch g_shell_ctrl_watch;
static Watch g_shell_proc_watch;
static Watch g_worker_read_watch;
static dispatch_queue_t g_gcd_queue = NULL;

static char g_self_exe[PATH_MAX];
static int g_self_exe_state = 0;

static long long now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (long long)ts.tv_sec * 1000LL + (long long)(ts.tv_nsec / 1000000LL);
}

static int set_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static int set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD, 0);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

static void set_nosigpipe(int fd) {
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
}

static int self_exe_path(void) {
    if (g_self_exe_state == 0) {
        char raw[PATH_MAX];
        uint32_t size = (uint32_t)sizeof(raw);
        if (_NSGetExecutablePath(raw, &size) != 0 || realpath(raw, g_self_exe) == NULL) {
            g_self_exe_state = -1;
        } else {
            g_self_exe_state = 1;
        }
    }
    return g_self_exe_state == 1 ? 0 : -1;
}

// Both ends of ctrl.sock and worker.sock verify that the peer runs as the same
// user from the same resolved executable path. This is an ownership/identity
// check, not a code signature.
static int peer_matches(int fd) {
    if (self_exe_path() != 0) return 0;

    struct xucred cred;
    socklen_t len = sizeof(cred);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &len) != 0) return 0;
    if (cred.cr_version != XUCRED_VERSION) return 0;
    if (cred.cr_uid != geteuid()) return 0;

    pid_t peer_pid = 0;
    len = sizeof(peer_pid);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer_pid, &len) != 0) return 0;
    if (peer_pid <= 0) return 0;

    char raw[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(peer_pid, raw, sizeof(raw)) <= 0) return 0;
    char resolved[PATH_MAX];
    if (realpath(raw, resolved) == NULL) return 0;
    return strcmp(g_self_exe, resolved) == 0;
}

static int path_has_nul(const uint8_t *data, size_t len) {
    return len > 0u && memchr(data, '\0', len) != NULL;
}

static int ensure_private_dir(const uint8_t *dir_arg, size_t len, char *out, size_t cap) {
    char candidate[PATH_MAX];
    if (len > 0u) {
        if (len >= sizeof(candidate) || path_has_nul(dir_arg, len)) return -1;
        memcpy(candidate, dir_arg, len);
        candidate[len] = '\0';
    } else {
        char base[PATH_MAX];
        size_t n = confstr(_CS_DARWIN_USER_TEMP_DIR, base, sizeof(base));
        if (n == 0u || n > sizeof(base)) {
            const char *tmp = getenv("TMPDIR");
            if (tmp && tmp[0]) {
                if (strlen(tmp) >= sizeof(base) - 1u) return -1;
                strcpy(base, tmp);
            } else {
                strcpy(base, "/tmp/");
            }
        }
        size_t blen = strlen(base);
        if (blen > 0u && base[blen - 1u] != '/') {
            if (blen + 1u >= sizeof(base)) return -1;
            base[blen] = '/';
            base[blen + 1u] = '\0';
            blen += 1u;
        }
        int wrote = snprintf(candidate, sizeof(candidate), "%spinshot-launch-%lu",
                             base, (unsigned long)geteuid());
        if (wrote <= 0 || (size_t)wrote >= sizeof(candidate)) return -1;
    }

    struct stat st;
    if (lstat(candidate, &st) != 0) {
        if (errno != ENOENT) return -2;
        if (mkdir(candidate, 0700) != 0 && errno != EEXIST) return -2;
        if (lstat(candidate, &st) != 0) return -2;
    }
    if (!S_ISDIR(st.st_mode)) return -5;
    if (st.st_uid != geteuid()) return -5;
    if ((st.st_mode & 0077u) != 0u) return -5;

    char resolved[PATH_MAX];
    if (realpath(candidate, resolved) == NULL) return -2;
    if (strlen(resolved) + strlen("/worker.sock") + 1u >
        sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return -1;
    }
    if (strlen(resolved) + 1u > cap) return -1;
    strcpy(out, resolved);
    return 0;
}

static int join_path(char *out, size_t cap, const char *dir, const char *name) {
    int n = snprintf(out, cap, "%s/%s", dir, name);
    if (n <= 0 || (size_t)n >= cap) return -1;
    return 0;
}

static int same_socket(const char *path, dev_t dev, ino_t ino) {
    struct stat cur;
    if (lstat(path, &cur) != 0) return 0;
    return S_ISSOCK(cur.st_mode) && cur.st_dev == dev && cur.st_ino == ino;
}

static int same_existing_entry(const char *path, const struct stat *expected) {
    struct stat cur;
    if (lstat(path, &cur) != 0) return 0;
    return cur.st_dev == expected->st_dev && cur.st_ino == expected->st_ino;
}

static void send_small_now(int fd, const char *msg) {
    size_t len = strlen(msg);
    size_t off = 0u;
    while (off < len) {
        ssize_t n = send(fd, msg + off, len - off, 0);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        break;
    }
}

static int wait_fd(int fd, short events, long long deadline) {
    for (;;) {
        long long left = deadline - now_ms();
        if (left <= 0) return -1;
        int wait = left > 1000LL ? 1000 : (int)left;
        struct pollfd pfd = {.fd = fd, .events = events};
        int rc = poll(&pfd, 1, wait);
        if (rc < 0 && errno == EINTR) continue;
        if (rc <= 0) return -1;
        return 0;
    }
}

// Returns 1 with *out_fd set, 0 when the listener is absent/refusing connections,
// or a negative error for timeout, identity mismatch or unexpected setup failure.
static int connect_verified(const char *sock_path, long long deadline, int *out_fd) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return PS_ERR_SETUP;
    if (set_cloexec(fd) != 0 || set_nonblocking(fd) != 0) {
        close(fd);
        return PS_ERR_SETUP;
    }
    set_nosigpipe(fd);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(sock_path) >= sizeof(addr.sun_path)) {
        close(fd);
        return PS_ERR_PATH;
    }
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));

    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc != 0) {
        int err = errno;
        if (err == EINPROGRESS || err == EAGAIN) {
            for (;;) {
                if (wait_fd(fd, POLLOUT, deadline) != 0) {
                    close(fd);
                    return PS_ERR_TIMEOUT;
                }
                int so_err = 0;
                socklen_t slen = sizeof(so_err);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) != 0) so_err = errno;
                if (so_err == 0) break;
                if (so_err == EINPROGRESS || so_err == EAGAIN) continue;
                close(fd);
                if (so_err == ENOENT || so_err == ECONNREFUSED || so_err == ECONNRESET) return 0;
                return PS_ERR_SETUP;
            }
        } else if (err == ENOENT || err == ECONNREFUSED || err == ECONNRESET) {
            close(fd);
            return 0;
        } else {
            close(fd);
            return PS_ERR_SETUP;
        }
    }

    if (!peer_matches(fd)) {
        close(fd);
        return PS_ERR_REJECTED;
    }
    *out_fd = fd;
    return 1;
}

// Returns 1 on success, 0 when the peer closed/reset, negative on timeout/error.
static int write_all_timeout(int fd, const char *buf, size_t len, long long deadline) {
    size_t off = 0u;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, 0);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (wait_fd(fd, POLLOUT, deadline) != 0) return PS_ERR_TIMEOUT;
            continue;
        }
        if (n < 0 && (errno == EPIPE || errno == ECONNRESET || errno == ENOTCONN ||
                      errno == ECONNREFUSED)) {
            return 0;
        }
        return PS_ERR_SETUP;
    }
    return 1;
}

// Returns 1 with a NUL-terminated line (without '\n'), 0 on EOF/reset,
// PS_ERR_TIMEOUT on deadline, PS_ERR_REJECTED on malformed line.
static int read_line_timeout(int fd, char *out, size_t cap, long long deadline) {
    size_t used = 0u;
    for (;;) {
        if (wait_fd(fd, POLLIN, deadline) != 0) return PS_ERR_TIMEOUT;
        char ch = 0;
        ssize_t n = recv(fd, &ch, 1u, 0);
        if (n > 0) {
            if (ch == '\n') {
                out[used] = '\0';
                return 1;
            }
            if (ch == '\r' || ch == '\0') return PS_ERR_REJECTED;
            if (used + 1u >= cap) return PS_ERR_REJECTED;
            out[used++] = ch;
            continue;
        }
        if (n == 0) return 0;
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
        if (errno == ECONNRESET || errno == EPIPE) return 0;
        return PS_ERR_SETUP;
    }
}

static int client_exchange(const char *sock_path, const char *request, char *out,
                           size_t out_cap, long long timeout_ms) {
    long long deadline = now_ms() + timeout_ms;
    int fd = -1;
    int cr = connect_verified(sock_path, deadline, &fd);
    if (cr <= 0) return cr;
    int wr = write_all_timeout(fd, request, strlen(request), deadline);
    if (wr != 1) {
        close(fd);
        return wr;
    }
    int rr = read_line_timeout(fd, out, out_cap, deadline);
    close(fd);
    return rr;
}

static int parse_i32_full(const char *s, int32_t *out) {
    if (s == NULL || *s == '\0') return 0;
    const char *p = s;
    if (*p == '-' || *p == '+') p++;
    if (*p == '\0') return 0;
    for (; *p != '\0'; p++) {
        if (*p < '0' || *p > '9') return 0;
    }
    errno = 0;
    char *end = NULL;
    long value = strtol(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0') return 0;
    if (value < (long)INT32_MIN || value > (long)INT32_MAX) return 0;
    *out = (int32_t)value;
    return 1;
}

static int parse_i32_sep(const char **cursor, int32_t *out, char sep) {
    const char *start = *cursor;
    const char *p = start;
    if (*p == '-' || *p == '+') p++;
    if (*p < '0' || *p > '9') return 0;
    while (*p >= '0' && *p <= '9') p++;
    if (*p != sep) return 0;
    size_t len = (size_t)(p - start);
    if (len >= 32u) return 0;
    char tmp[32];
    memcpy(tmp, start, len);
    tmp[len] = '\0';
    if (!parse_i32_full(tmp, out)) return 0;
    *cursor = (sep == '\0') ? p : p + 1;
    return 1;
}

static int parse_ctrl_line(const char *line, int32_t *evt, int32_t *arg1, int32_t *arg2) {
    if (strncmp(line, "CTRL ", 5u) != 0) return 0;
    const char *p = line + 5;
    if (!parse_i32_sep(&p, evt, ' ')) return 0;
    if (!parse_i32_sep(&p, arg1, ' ')) return 0;
    if (!parse_i32_sep(&p, arg2, '\0')) return 0;
    return *p == '\0';
}

static void watch_ctx_free(WatchCancelCtx *ctx) {
    if (ctx == NULL) return;
    pthread_mutex_destroy(&ctx->mu);
    pthread_cond_destroy(&ctx->cv);
    free(ctx);
}

static dispatch_queue_t gcd_queue(void) {
    if (g_gcd_queue == NULL) {
        g_gcd_queue = dispatch_queue_create("com.pinshot.worker-watch", DISPATCH_QUEUE_SERIAL);
    }
    return g_gcd_queue;
}

// Watches a dup of a listening socket or a proc-exit descriptor on a private
// serial GCD queue so every suspend/resume/cancel transition is serialized.
// The source suspends itself after posting one wakeup and stays suspended until
// the matching poll function drains pending work and calls watch_rearm().
static int watch_install(Watch *w, int fd_or_pid, int is_proc) {
    PinshotWakeupFn wakeup = (PinshotWakeupFn)dlsym(RTLD_DEFAULT, "pinshot_ui_post_wakeup");
    if (wakeup == NULL) return 0;
    dispatch_queue_t queue = gcd_queue();
    if (queue == NULL) return 0;

    int wfd = -1;
    if (!is_proc) {
        wfd = dup(fd_or_pid);
        if (wfd < 0) return 0;
        (void)set_cloexec(wfd);
    }

    WatchCancelCtx *ctx = (WatchCancelCtx *)calloc(1u, sizeof(*ctx));
    if (ctx == NULL) {
        if (wfd >= 0) close(wfd);
        return 0;
    }
    ctx->fd = wfd;
    if (pthread_mutex_init(&ctx->mu, NULL) != 0) {
        free(ctx);
        if (wfd >= 0) close(wfd);
        return 0;
    }
    if (pthread_cond_init(&ctx->cv, NULL) != 0) {
        pthread_mutex_destroy(&ctx->mu);
        free(ctx);
        if (wfd >= 0) close(wfd);
        return 0;
    }

    dispatch_source_t src = NULL;
    if (is_proc) {
        src = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)fd_or_pid,
                                     DISPATCH_PROC_EXIT, queue);
    } else {
        src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)wfd, 0u, queue);
    }
    if (src == NULL) {
        pthread_cond_destroy(&ctx->cv);
        pthread_mutex_destroy(&ctx->mu);
        free(ctx);
        if (wfd >= 0) close(wfd);
        return 0;
    }

    atomic_store(&w->suspended, 0);
    atomic_store(&w->fired, 0);
    w->src = src;
    w->ctx = ctx;
    w->wakeup = wakeup;
    w->is_proc = is_proc;
    w->active = 1;

    dispatch_source_set_event_handler(src, ^{
        if (is_proc) atomic_store(&w->fired, 1);
        if (atomic_exchange(&w->suspended, 1) == 0) {
            dispatch_suspend(src);
            if (w->wakeup != NULL) {
                w->wakeup();
            }
        }
    });
    dispatch_source_set_cancel_handler(src, ^{
        if (ctx->fd >= 0) close(ctx->fd);
        pthread_mutex_lock(&ctx->mu);
        ctx->closed = 1;
        pthread_cond_signal(&ctx->cv);
        pthread_mutex_unlock(&ctx->mu);
    });
    dispatch_resume(src);
    return 1;
}

static void watch_rearm(Watch *w) {
    if (!w->active || w->src == NULL) return;
    dispatch_queue_t queue = gcd_queue();
    if (queue == NULL) return;
    if (atomic_load(&w->suspended) == 0) return;
    dispatch_source_t src = w->src;
    dispatch_sync(queue, ^{
        if (atomic_exchange(&w->suspended, 0) != 0) {
            dispatch_resume(src);
        }
    });
}

static void watch_teardown(Watch *w) {
    dispatch_source_t src = w->src;
    WatchCancelCtx *ctx = w->ctx;
    w->src = NULL;
    w->ctx = NULL;
    w->active = 0;
    w->wakeup = NULL;
    w->is_proc = 0;
    if (src == NULL) {
        watch_ctx_free(ctx);
        return;
    }
    dispatch_queue_t queue = gcd_queue();
    if (queue != NULL) {
        dispatch_sync(queue, ^{
            dispatch_source_cancel(src);
            // Never release a suspended source: cancel, then balance any outstanding suspend.
            if (atomic_exchange(&w->suspended, 0) != 0) {
                dispatch_resume(src);
            }
        });
    }
    if (ctx != NULL) {
        pthread_mutex_lock(&ctx->mu);
        while (!ctx->closed) {
            pthread_cond_wait(&ctx->cv, &ctx->mu);
        }
        pthread_mutex_unlock(&ctx->mu);
    }
    dispatch_release(src);
    atomic_store(&w->suspended, 0);
    atomic_store(&w->fired, 0);
    watch_ctx_free(ctx);
}

static int probe_existing_socket(const char *sock_path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    (void)set_cloexec(fd);
    (void)set_nonblocking(fd);
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc == 0) {
        close(fd);
        return 1;
    }
    int err = errno;
    close(fd);
    if (err == ECONNREFUSED || err == ENOENT) return 0;
    if (err == EINPROGRESS || err == EAGAIN) return 1;
    return -1;
}

// Returns 1 with a listening socket, or negative on failure. A stale socket owned
// by the same user is removed only after verifying its inode; a live or foreign
// entry is never removed.
static int bind_server_socket(const char *sock_path, int *out_fd, dev_t *out_dev, ino_t *out_ino) {
    if (strlen(sock_path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return PS_ERR_PATH;

    struct stat existing;
    if (lstat(sock_path, &existing) == 0) {
        if (!S_ISSOCK(existing.st_mode) || existing.st_uid != geteuid()) {
            return PS_ERR_PATH;
        }
        int live = probe_existing_socket(sock_path);
        if (live != 0) return PS_ERR_PATH;
        if (!same_existing_entry(sock_path, &existing)) return PS_ERR_PATH;
        if (unlink(sock_path) != 0) return PS_ERR_PATH;
    } else if (errno != ENOENT) {
        return PS_ERR_PATH;
    }

    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0) return PS_ERR_SETUP;
    (void)set_cloexec(lfd);
    set_nosigpipe(lfd);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));

    mode_t old_mask = umask(077);
    int bound = bind(lfd, (struct sockaddr *)&addr, sizeof(addr));
    umask(old_mask);
    if (bound != 0) {
        close(lfd);
        return PS_ERR_SETUP;
    }

    struct stat own;
    if (lstat(sock_path, &own) != 0 || !S_ISSOCK(own.st_mode) || own.st_uid != geteuid()) {
        close(lfd);
        return PS_ERR_PATH;
    }
    if (listen(lfd, (int)PS_MAX_CONNS) != 0) {
        close(lfd);
        if (same_existing_entry(sock_path, &own)) (void)unlink(sock_path);
        return PS_ERR_SETUP;
    }
    if (set_nonblocking(lfd) != 0) {
        close(lfd);
        if (same_existing_entry(sock_path, &own)) (void)unlink(sock_path);
        return PS_ERR_SETUP;
    }

    *out_fd = lfd;
    *out_dev = own.st_dev;
    *out_ino = own.st_ino;
    return 1;
}

static void conn_close(Conn *c) {
    if (c->fd >= 0) close(c->fd);
    c->fd = -1;
    c->state = CONN_FREE;
    c->len = 0u;
    c->buf[0] = '\0';
    c->deadline_ms = 0;
}

static void conns_reset(Conn *conns, size_t count) {
    for (size_t i = 0u; i < count; i++) {
        memset(&conns[i], 0, sizeof(conns[i]));
        conns[i].fd = -1;
        conns[i].state = CONN_FREE;
    }
}

static void conns_close_all(Conn *conns, size_t count) {
    for (size_t i = 0u; i < count; i++) {
        if (conns[i].state != CONN_FREE || conns[i].fd >= 0) conn_close(&conns[i]);
    }
}

static void server_accept_pending(int listen_fd, Conn *conns, long long now) {
    for (size_t batch = 0u; batch < PS_ACCEPT_BATCH; batch++) {
        int cfd = accept(listen_fd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            return;
        }
        if (set_nonblocking(cfd) != 0 || set_cloexec(cfd) != 0) {
            close(cfd);
            continue;
        }
        set_nosigpipe(cfd);
        if (!peer_matches(cfd)) {
            send_small_now(cfd, "ERR unauthorized\n");
            close(cfd);
            continue;
        }
        int slot = -1;
        for (size_t i = 0u; i < PS_MAX_CONNS; i++) {
            if (conns[i].state == CONN_FREE) {
                slot = (int)i;
                break;
            }
        }
        if (slot < 0) {
            send_small_now(cfd, "ERR busy\n");
            close(cfd);
            continue;
        }
        Conn *c = &conns[slot];
        memset(c, 0, sizeof(*c));
        c->fd = cfd;
        c->state = CONN_READING;
        c->deadline_ms = now + PS_READ_TIMEOUT_MS;
    }
}

// Returns 1 with one complete line in c->buf, 0 if more data is needed,
// and -1 when the connection must be closed (EOF, timeout, malformed or
// oversized line).
static int conn_read_line(Conn *c, long long now) {
    if (c->state != CONN_READING) return 0;
    if (now >= c->deadline_ms) return -1;
    for (;;) {
        if (c->len + 1u >= sizeof(c->buf)) return -1;
        size_t old_len = c->len;
        ssize_t n = recv(c->fd, c->buf + old_len, sizeof(c->buf) - 1u - old_len, 0);
        if (n > 0) {
            size_t new_len = old_len + (size_t)n;
            ssize_t nl = -1;
            for (size_t i = old_len; i < new_len; i++) {
                char ch = c->buf[i];
                if (ch == '\r' || ch == '\0') return -1;
                if (ch == '\n') {
                    if (nl >= 0) return -1;
                    nl = (ssize_t)i;
                }
            }
            if (nl >= 0) {
                if ((size_t)nl + 1u != new_len) return -1;
                c->buf[nl] = '\0';
                c->len = (size_t)nl;
                return 1;
            }
            c->len = new_len;
            c->buf[c->len] = '\0';
            continue;
        }
        if (n == 0) return -1;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
        return -1;
    }
}

static void conn_send_close(Conn *c, const char *msg) {
    if (c->state != CONN_FREE && c->fd >= 0) {
        (void)write_all_timeout(c->fd, msg, strlen(msg), now_ms() + 1000LL);
    }
    conn_close(c);
}

static void shell_state_reset(void) {
    memset(&g_shell, 0, sizeof(g_shell));
    g_shell.listen_fd = -1;
    g_shell.surfaced_conn = -1;
    g_shell.surfaced_evt = PINSHOT_CTRL_EVT_NONE;
    conns_reset(g_shell.conns, PS_MAX_CONNS);
}

static void worker_state_reset(void) {
    memset(&g_worker, 0, sizeof(g_worker));
    g_worker.listen_fd = -1;
    conns_reset(g_worker.conns, PS_MAX_CONNS);
}

static void pending_clear(void) {
    g_shell.pending.head = 0u;
    g_shell.pending.tail = 0u;
    g_shell.pending.count = 0u;
}

static int pending_push(int cmd) {
    if (cmd == PINSHOT_WORKER_CMD_CAPTURE && g_shell.pending.count > 0u) {
        size_t last = (g_shell.pending.tail + PS_QUEUE_CAP - 1u) % PS_QUEUE_CAP;
        if (g_shell.pending.cmds[last] == PINSHOT_WORKER_CMD_CAPTURE) return 1;
    }
    if (g_shell.pending.count >= PS_QUEUE_CAP) return PS_ERR_REJECTED;
    g_shell.pending.cmds[g_shell.pending.tail] = cmd;
    g_shell.pending.tail = (g_shell.pending.tail + 1u) % PS_QUEUE_CAP;
    g_shell.pending.count += 1u;
    return 1;
}

static int pending_peek(void) {
    return g_shell.pending.cmds[g_shell.pending.head];
}

static void pending_pop(void) {
    if (g_shell.pending.count == 0u) return;
    g_shell.pending.head = (g_shell.pending.head + 1u) % PS_QUEUE_CAP;
    g_shell.pending.count -= 1u;
}

static int event_push(int evt, int32_t arg1, int32_t arg2, int conn) {
    if (g_shell.ecount >= PS_EVENT_CAP) return 0;
    g_shell.events[g_shell.etail] = (CtrlEvent){
        .evt = evt,
        .arg1 = arg1,
        .arg2 = arg2,
        .conn = conn,
    };
    g_shell.etail = (g_shell.etail + 1u) % PS_EVENT_CAP;
    g_shell.ecount += 1u;
    return 1;
}

static int event_pop(CtrlEvent *out) {
    if (g_shell.ecount == 0u) return 0;
    *out = g_shell.events[g_shell.ehead];
    g_shell.ehead = (g_shell.ehead + 1u) % PS_EVENT_CAP;
    g_shell.ecount -= 1u;
    return 1;
}

static int worker_queue_push(int cmd) {
    if (g_worker.qcount >= PS_QUEUE_CAP) return 0;
    g_worker.queue[g_worker.qtail] = cmd;
    g_worker.qtail = (g_worker.qtail + 1u) % PS_QUEUE_CAP;
    g_worker.qcount += 1u;
    return 1;
}

static int worker_queue_pop(void) {
    if (g_worker.qcount == 0u) return PINSHOT_WORKER_CMD_NONE;
    int cmd = g_worker.queue[g_worker.qhead];
    g_worker.qhead = (g_worker.qhead + 1u) % PS_QUEUE_CAP;
    g_worker.qcount -= 1u;
    return cmd;
}

static int shell_mark_worker_dead(pid_t pid, int queue_event, int status) {
    if (pid <= 0 || g_shell.worker_pid != pid) return 0;
    g_shell.worker_pid = 0;
    g_shell.worker_ready = 0;
    pending_clear();
    watch_teardown(&g_shell_proc_watch);
    if (queue_event) {
        (void)event_push(PINSHOT_CTRL_EVT_WORKER_EXITED, (int32_t)pid, (int32_t)status, -1);
    }
    return 1;
}

static int shell_reap_worker(void) {
    if (g_shell.worker_pid <= 0) return 0;
    pid_t pid = g_shell.worker_pid;
    int status = 0;
    for (;;) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid) {
            (void)shell_mark_worker_dead(pid, 1, status);
            return 0;
        }
        if (r == 0) return 1;
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) {
            (void)shell_mark_worker_dead(pid, 1, 0);
            return 0;
        }
    }
}

static int shell_reap_timed(pid_t pid, int timeout_ms, int *status_out) {
    long long deadline = now_ms() + (timeout_ms > 0 ? timeout_ms : 0);
    for (;;) {
        int status = 0;
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid) {
            *status_out = status;
            return 1;
        }
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) {
            *status_out = 0;
            return 1;
        }
        if (now_ms() >= deadline) return 0;
        usleep(10 * 1000);
    }
}

static void shell_abandon_worker(void) {
    pid_t pid = g_shell.worker_pid;
    if (pid <= 0) return;
    int status = 0;
    if (!shell_reap_timed(pid, 100, &status)) {
        (void)kill(pid, SIGTERM);
        (void)shell_reap_timed(pid, 200, &status);
    }
    (void)shell_mark_worker_dead(pid, 1, status);
}

static int shell_send_cmd_sync(int32_t cmd) {
    char req[32];
    int n = snprintf(req, sizeof(req), "CMD %d\n", (int)cmd);
    if (n <= 0 || (size_t)n >= sizeof(req)) return PS_ERR_ARGS;
    char reply[32];
    int rc = client_exchange(g_shell.worker_sock_path, req, reply, sizeof(reply), PS_CMD_TIMEOUT_MS);
    if (rc == 1) {
        return strcmp(reply, "OK") == 0 ? 1 : PS_ERR_REJECTED;
    }
    if (rc == 0) return 0;
    return rc;
}

static int shell_flush_pending(void) {
    while (g_shell.pending.count > 0u) {
        int cmd = pending_peek();
        int rc = shell_send_cmd_sync(cmd);
        if (rc == 1) {
            pending_pop();
            continue;
        }
        if (rc == 0) shell_abandon_worker();
        return rc;
    }
    return 1;
}

static int shell_spawn_worker(int32_t idle_ms) {
    if (self_exe_path() != 0) return PS_ERR_PATH;
    if (g_shell.worker_pid > 0) return PS_ERR_REJECTED;

    int idle = idle_ms > 0 ? (int)idle_ms : PS_DEFAULT_IDLE_MS;
    char idle_buf[32];
    int n = snprintf(idle_buf, sizeof(idle_buf), "%d", idle);
    if (n <= 0 || (size_t)n >= sizeof(idle_buf)) return PS_ERR_ARGS;

    char *argv[9];
    int i = 0;
    argv[i++] = g_self_exe;
    argv[i++] = "--worker";
    if (g_shell.custom_dir) {
        argv[i++] = "--worker-dir";
        argv[i++] = g_shell.dir_path;
    }
    argv[i++] = "--idle-ms";
    argv[i++] = idle_buf;
    argv[i] = NULL;

    pid_t pid = 0;
    int rc = posix_spawn(&pid, g_self_exe, NULL, NULL, argv, environ);
    if (rc != 0 || pid <= 0) return PS_ERR_SETUP;

    g_shell.worker_pid = pid;
    g_shell.worker_ready = 0;
    pending_clear();
    (void)watch_install(&g_shell_proc_watch, (int)pid, 1);
    return 1;
}

int32_t pinshot_shell_ctrl_start(const uint8_t *dir, size_t dir_len) {
    if (dir_len > 0u && dir == NULL) return PS_ERR_ARGS;

    char dir_path[PATH_MAX];
    int prepared = ensure_private_dir(dir, dir_len, dir_path, sizeof(dir_path));
    if (prepared != 0) return (int32_t)prepared;

    if (g_shell.running) {
        if (strcmp(g_shell.dir_path, dir_path) == 0) return 1;
        return PS_ERR_ARGS;
    }

    shell_state_reset();
    strlcpy(g_shell.dir_path, dir_path, sizeof(g_shell.dir_path));
    g_shell.custom_dir = dir_len > 0u ? 1 : 0;
    if (join_path(g_shell.ctrl_sock_path, sizeof(g_shell.ctrl_sock_path),
                  dir_path, "ctrl.sock") != 0) {
        shell_state_reset();
        return PS_ERR_ARGS;
    }
    if (join_path(g_shell.worker_sock_path, sizeof(g_shell.worker_sock_path),
                  dir_path, "worker.sock") != 0) {
        shell_state_reset();
        return PS_ERR_ARGS;
    }

    int lfd = -1;
    dev_t dev = 0;
    ino_t ino = 0;
    int bound = bind_server_socket(g_shell.ctrl_sock_path, &lfd, &dev, &ino);
    if (bound != 1) {
        shell_state_reset();
        return (int32_t)bound;
    }

    g_shell.listen_fd = lfd;
    g_shell.sock_dev = dev;
    g_shell.sock_ino = ino;
    g_shell.running = 1;
    (void)watch_install(&g_shell_ctrl_watch, lfd, 0);
    return 1;
}

void pinshot_shell_ctrl_stop(void) {
    if (!g_shell.running) return;
    watch_teardown(&g_shell_ctrl_watch);
    watch_teardown(&g_shell_proc_watch);
    conns_close_all(g_shell.conns, PS_MAX_CONNS);
    if (g_shell.listen_fd >= 0) close(g_shell.listen_fd);
    if (same_socket(g_shell.ctrl_sock_path, g_shell.sock_dev, g_shell.sock_ino)) {
        (void)unlink(g_shell.ctrl_sock_path);
    }
    shell_state_reset();
}

int32_t pinshot_shell_worker_send(int32_t cmd, int32_t idle_ms) {
    if (cmd < PINSHOT_WORKER_CMD_CAPTURE || cmd > PINSHOT_WORKER_CMD_OPEN_ABOUT) {
        return PS_ERR_ARGS;
    }
    if (!g_shell.running) return PS_ERR_ARGS;

    int no_spawn = (cmd == PINSHOT_WORKER_CMD_SHUTDOWN ||
                    cmd == PINSHOT_WORKER_CMD_PREFS_SYNC ||
                    cmd == PINSHOT_WORKER_CMD_SWITCH_COMMAND);
    int alive = shell_reap_worker();
    if (alive) {
        if (g_shell.worker_ready) {
            int rc = shell_send_cmd_sync(cmd);
            if (rc == 1) return 1;
            if (rc == 0) {
                shell_abandon_worker();
                if (no_spawn) return 0;
            } else {
                return rc;
            }
        } else {
            return pending_push((int)cmd);
        }
    }

    if (no_spawn) return 0;
    int sr = shell_spawn_worker(idle_ms);
    if (sr != 1) return sr;
    return pending_push((int)cmd);
}

int32_t pinshot_shell_worker_alive(void) {
    if (!g_shell.running) return 0;
    return shell_reap_worker() ? 1 : 0;
}

void pinshot_shell_worker_shutdown(int32_t timeout_ms) {
    if (!g_shell.running) return;
    if (!shell_reap_worker()) return;
    pid_t pid = g_shell.worker_pid;
    if (pid <= 0) return;

    int status = 0;
    if (g_shell.worker_ready) {
        (void)shell_send_cmd_sync(PINSHOT_WORKER_CMD_SHUTDOWN);
    } else {
        pending_clear();
    }

    int wait_ms = timeout_ms > 0 ? (int)timeout_ms : 0;
    if (!shell_reap_timed(pid, wait_ms, &status)) {
        (void)kill(pid, SIGTERM);
        if (!shell_reap_timed(pid, 200, &status)) {
            (void)kill(pid, SIGKILL);
            for (;;) {
                pid_t r = waitpid(pid, &status, 0);
                if (r == pid) break;
                if (r < 0 && errno == EINTR) continue;
                status = 0;
                break;
            }
        }
    }
    (void)shell_mark_worker_dead(pid, 1, status);
}

int32_t pinshot_shell_ctrl_poll(void) {
    if (!g_shell.running) return PINSHOT_CTRL_EVT_NONE;
    long long now = now_ms();

    if (g_shell.worker_pid > 0) {
        (void)shell_reap_worker();
    }

    server_accept_pending(g_shell.listen_fd, g_shell.conns, now);
    for (size_t i = 0u; i < PS_MAX_CONNS; i++) {
        Conn *c = &g_shell.conns[i];
        if (c->state != CONN_READING) continue;
        int rr = conn_read_line(c, now);
        if (rr < 0) {
            conn_close(c);
            continue;
        }
        if (rr == 0) continue;

        if (strncmp(c->buf, "READY ", 6u) == 0) {
            int32_t rpid = 0;
            if (!parse_i32_full(c->buf + 6, &rpid) || rpid <= 0) {
                conn_send_close(c, "ERR bad-request\n");
            } else if (g_shell.worker_pid <= 0 || (pid_t)rpid != g_shell.worker_pid) {
                conn_send_close(c, "ERR rejected\n");
            } else {
                conn_send_close(c, "OK 1\n");
                g_shell.worker_ready = 1;
                (void)shell_flush_pending();
                (void)event_push(PINSHOT_CTRL_EVT_WORKER_READY, rpid, 0, -1);
            }
            continue;
        }

        int32_t evt = 0;
        int32_t arg1 = 0;
        int32_t arg2 = 0;
        if (parse_ctrl_line(c->buf, &evt, &arg1, &arg2) &&
            evt >= PINSHOT_CTRL_EVT_WORKER_READY && evt <= PINSHOT_CTRL_EVT_RELAUNCH) {
            if (!event_push(evt, arg1, arg2, (int)i)) {
                conn_send_close(c, "ERR busy\n");
            } else {
                c->state = CONN_QUEUED;
            }
        } else {
            conn_send_close(c, "ERR bad-request\n");
        }
    }

    watch_rearm(&g_shell_ctrl_watch);
    if (g_shell.worker_pid > 0) watch_rearm(&g_shell_proc_watch);

    if (g_shell.awaiting_reply) return PINSHOT_CTRL_EVT_NONE;
    while (g_shell.ecount > 0u) {
        CtrlEvent item;
        if (!event_pop(&item)) break;
        if (item.conn >= 0) {
            if (item.conn >= (int)PS_MAX_CONNS) continue;
            Conn *c = &g_shell.conns[item.conn];
            if (c->state != CONN_QUEUED) continue;
            c->state = CONN_SURFACED;
            g_shell.surfaced_evt = item.evt;
            g_shell.surfaced_arg1 = item.arg1;
            g_shell.surfaced_arg2 = item.arg2;
            g_shell.surfaced_conn = item.conn;
            g_shell.awaiting_reply = 1;
            return item.evt;
        }
        g_shell.surfaced_evt = item.evt;
        g_shell.surfaced_arg1 = item.arg1;
        g_shell.surfaced_arg2 = item.arg2;
        g_shell.surfaced_conn = -1;
        g_shell.awaiting_reply = 0;
        return item.evt;
    }
    return PINSHOT_CTRL_EVT_NONE;
}

int32_t pinshot_shell_ctrl_arg1(void) {
    if (!g_shell.running) return 0;
    return g_shell.surfaced_arg1;
}

int32_t pinshot_shell_ctrl_arg2(void) {
    if (!g_shell.running) return 0;
    return g_shell.surfaced_arg2;
}

void pinshot_shell_ctrl_reply(int32_t code) {
    if (!g_shell.running || !g_shell.awaiting_reply) return;
    int ci = g_shell.surfaced_conn;
    g_shell.awaiting_reply = 0;
    g_shell.surfaced_conn = -1;
    g_shell.surfaced_evt = PINSHOT_CTRL_EVT_NONE;
    g_shell.surfaced_arg1 = 0;
    g_shell.surfaced_arg2 = 0;
    if (ci < 0 || ci >= (int)PS_MAX_CONNS) return;
    Conn *c = &g_shell.conns[ci];
    if (c->state != CONN_SURFACED) return;
    char reply[64];
    int n = snprintf(reply, sizeof(reply), "OK %d\n", (int)code);
    if (n > 0 && (size_t)n < sizeof(reply)) {
        (void)write_all_timeout(c->fd, reply, (size_t)n, now_ms() + 1000LL);
    }
    conn_close(c);
}

int32_t pinshot_worker_start(const uint8_t *dir, size_t dir_len) {
    if (dir_len > 0u && dir == NULL) return PS_ERR_ARGS;

    char dir_path[PATH_MAX];
    int prepared = ensure_private_dir(dir, dir_len, dir_path, sizeof(dir_path));
    if (prepared != 0) return (int32_t)prepared;

    if (g_worker.running) {
        if (strcmp(g_worker.dir_path, dir_path) == 0) return 1;
        return PS_ERR_ARGS;
    }

    worker_state_reset();
    strlcpy(g_worker.dir_path, dir_path, sizeof(g_worker.dir_path));
    if (join_path(g_worker.worker_sock_path, sizeof(g_worker.worker_sock_path),
                  dir_path, "worker.sock") != 0) {
        worker_state_reset();
        return PS_ERR_ARGS;
    }
    if (join_path(g_worker.ctrl_sock_path, sizeof(g_worker.ctrl_sock_path),
                  dir_path, "ctrl.sock") != 0) {
        worker_state_reset();
        return PS_ERR_ARGS;
    }

    int lfd = -1;
    dev_t dev = 0;
    ino_t ino = 0;
    int bound = bind_server_socket(g_worker.worker_sock_path, &lfd, &dev, &ino);
    if (bound != 1) {
        worker_state_reset();
        return (int32_t)bound;
    }

    g_worker.listen_fd = lfd;
    g_worker.sock_dev = dev;
    g_worker.sock_ino = ino;
    g_worker.running = 1;
    (void)watch_install(&g_worker_read_watch, lfd, 0);

    char req[64];
    int n = snprintf(req, sizeof(req), "READY %d\n", (int)getpid());
    if (n > 0 && (size_t)n < sizeof(req)) {
        char reply[32];
        (void)client_exchange(g_worker.ctrl_sock_path, req, reply, sizeof(reply),
                              PS_CMD_TIMEOUT_MS);
    }
    return 1;
}

int32_t pinshot_worker_poll(void) {
    if (!g_worker.running) return PINSHOT_WORKER_CMD_NONE;
    long long now = now_ms();

    server_accept_pending(g_worker.listen_fd, g_worker.conns, now);
    for (size_t i = 0u; i < PS_MAX_CONNS; i++) {
        Conn *c = &g_worker.conns[i];
        if (c->state != CONN_READING) continue;
        int rr = conn_read_line(c, now);
        if (rr < 0) {
            conn_close(c);
            continue;
        }
        if (rr == 0) continue;

        int32_t cmd = 0;
        if (strncmp(c->buf, "CMD ", 4u) == 0 &&
            parse_i32_full(c->buf + 4, &cmd) &&
            cmd >= PINSHOT_WORKER_CMD_CAPTURE && cmd <= PINSHOT_WORKER_CMD_OPEN_ABOUT) {
            if (!worker_queue_push((int)cmd)) {
                conn_send_close(c, "ERR busy\n");
            } else {
                conn_send_close(c, "OK\n");
            }
        } else {
            conn_send_close(c, "ERR bad-request\n");
        }
    }

    watch_rearm(&g_worker_read_watch);
    if (g_worker.qcount > 0u) return worker_queue_pop();
    return PINSHOT_WORKER_CMD_NONE;
}

void pinshot_worker_stop(void);

int32_t pinshot_worker_stop_idle(void) {
    if (!g_worker.running) return 1;
    for (size_t i = 0u; i < PS_MAX_CONNS; i++) {
        if (g_worker.conns[i].state != CONN_FREE) return 0;
    }
    if (g_worker.qcount > 0u) return 0;
    pinshot_worker_stop();
    return 1;
}

void pinshot_worker_stop(void) {
    if (!g_worker.running) return;
    watch_teardown(&g_worker_read_watch);
    conns_close_all(g_worker.conns, PS_MAX_CONNS);
    if (g_worker.listen_fd >= 0) close(g_worker.listen_fd);
    if (same_socket(g_worker.worker_sock_path, g_worker.sock_dev, g_worker.sock_ino)) {
        (void)unlink(g_worker.worker_sock_path);
    }
    worker_state_reset();
}

int32_t pinshot_worker_ctrl_call(int32_t evt, int32_t arg1, int32_t arg2) {
    if (evt < PINSHOT_CTRL_EVT_WORKER_READY || evt > PINSHOT_CTRL_EVT_RELAUNCH) {
        return PS_ERR_ARGS;
    }
    if (!g_worker.running) return PS_ERR_ARGS;

    char req[96];
    int n = snprintf(req, sizeof(req), "CTRL %d %d %d\n", (int)evt, (int)arg1, (int)arg2);
    if (n <= 0 || (size_t)n >= sizeof(req)) return PS_ERR_ARGS;
    char reply[64];
    int rc = client_exchange(g_worker.ctrl_sock_path, req, reply, sizeof(reply),
                             PS_CTRL_CALL_TIMEOUT_MS);
    if (rc != 1) return -1;
    if (strncmp(reply, "OK ", 3u) != 0) return -1;
    int32_t code = 0;
    if (!parse_i32_full(reply + 3, &code)) return -1;
    return code;
}
