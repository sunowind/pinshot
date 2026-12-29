// Pinshot launch IPC bridge: one long-lived owner per user/private directory accepts
// fixed launch commands over a Unix domain socket. Both ends must share the same UID
// and resolved executable path. Nothing here starts windows, captures screens or touches
// the clipboard; callers only pass small integer commands.

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pthread.h>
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
#include <time.h>
#include <unistd.h>

// Resolved dynamically so headless C builds/tests keep zero AppKit/Foundation
// dependency and no dispatch watcher is installed when no UI shell is linked.
typedef void (*PinshotWakeupFn)(void);

#define PINSHOT_LAUNCH_CMD_NONE 0
#define PINSHOT_LAUNCH_CMD_CAPTURE 1
#define PINSHOT_LAUNCH_CMD_PIN_CLIPBOARD 2
#define PINSHOT_LAUNCH_CMD_STANDALONE 3
#define PINSHOT_LAUNCH_CMD_COMMAND 4

#define PINSHOT_LAUNCH_ERR_ARGS (-1)
#define PINSHOT_LAUNCH_ERR_SETUP (-2)
#define PINSHOT_LAUNCH_ERR_REJECTED (-3)
#define PINSHOT_LAUNCH_ERR_DELIVERY (-4)
#define PINSHOT_LAUNCH_ERR_PATH (-5)

#define PINSHOT_LAUNCH_CLIENT_TIMEOUT_MS 2000LL
#define PINSHOT_LAUNCH_READ_TIMEOUT_MS 2000LL
#define PINSHOT_LAUNCH_MAX_CONNS 16u
#define PINSHOT_LAUNCH_ACCEPT_BATCH 8u
#define PINSHOT_LAUNCH_QUEUE_CAP 32u
#define PINSHOT_LAUNCH_LINE_CAP 128u
#define PINSHOT_LAUNCH_OUT_CAP 64u

enum ConnState {
    CONN_FREE = 0,
    CONN_READING = 1,
    CONN_QUEUED = 2,
    CONN_SURFACED = 3,
    CONN_OUT = 4,
};

typedef struct Conn {
    int fd;
    int state;
    int cmd;
    size_t len;
    char buf[PINSHOT_LAUNCH_LINE_CAP];
    char out[PINSHOT_LAUNCH_OUT_CAP];
    size_t out_len;
    size_t out_off;
    long long deadline_ms;
} Conn;

typedef struct QueueItem {
    int conn;
    int cmd;
} QueueItem;

static struct {
    int running;
    int lock_fd;
    int listen_fd;
    dev_t sock_dev;
    ino_t sock_ino;
    char dir_path[PATH_MAX];
    char sock_path[PATH_MAX];
    Conn conns[PINSHOT_LAUNCH_MAX_CONNS];
    QueueItem queue[PINSHOT_LAUNCH_QUEUE_CAP];
    size_t qhead;
    size_t qtail;
    size_t qcount;
    int surfaced_cmd;
    int surfaced_conn;
} g_launch;

typedef struct WatchCancelCtx {
    int fd;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int closed;
} WatchCancelCtx;

static dispatch_queue_t g_watch_queue = NULL;
static dispatch_source_t g_watch_src = NULL;
static WatchCancelCtx *g_watch_ctx = NULL;
static PinshotWakeupFn g_watch_wakeup = NULL;
static _Atomic int g_watch_suspended = 0;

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

static int self_exe_path(const char *out) {
    (void)out;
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

static int self_matches(const char *path) {
    return strcmp(g_self_exe, path) == 0;
}

// Both server and client verify that the peer runs as the same user from the same
// resolved executable path. This is an ownership/identity check, not a code signature.
static int peer_matches(int fd) {
    if (self_exe_path(g_self_exe) != 0) return 0;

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
    return self_matches(resolved);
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
    if (strlen(resolved) + strlen("/launch.sock") + 1u > sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return -1;
    }
    if (strlen(resolved) + 1u > cap) return -1;
    strcpy(out, resolved);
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

// Two physical A-Z labels, encoded in the high/low bytes of a positive code.
// No arbitrary command string or shortcut payload crosses the socket.
static int valid_keys(int cmd) {
    int a = cmd / 256, b = cmd % 256;
    return a >= 'A' && a <= 'Z' && b >= 'A' && b <= 'Z' && a != b;
}

static const char *command_name(int cmd) {
    if (valid_keys(cmd)) {
        static char name[] = "Standalone XY";
        name[11] = (char)(cmd / 256);
        name[12] = (char)(cmd % 256);
        return name;
    }
    switch (cmd) {
        case PINSHOT_LAUNCH_CMD_CAPTURE: return "Capture";
        case PINSHOT_LAUNCH_CMD_PIN_CLIPBOARD: return "PinClipboard";
        case PINSHOT_LAUNCH_CMD_STANDALONE: return "Standalone";
        case PINSHOT_LAUNCH_CMD_COMMAND: return "Command";
        default: return "";
    }
}

static int parse_command(const char *line) {
    if (strcmp(line, "Capture") == 0) return PINSHOT_LAUNCH_CMD_CAPTURE;
    if (strcmp(line, "PinClipboard") == 0) return PINSHOT_LAUNCH_CMD_PIN_CLIPBOARD;
    if (strlen(line) == 13 && memcmp(line, "Standalone ", 11) == 0) {
        int pair = (unsigned char)line[11] * 256 + (unsigned char)line[12];
        return valid_keys(pair) ? pair : 0;
    }
    if (strcmp(line, "Standalone") == 0) return PINSHOT_LAUNCH_CMD_STANDALONE;
    if (strcmp(line, "Command") == 0) return PINSHOT_LAUNCH_CMD_COMMAND;
    return 0;
}

static void conn_close(Conn *c) {
    if (c->fd >= 0) close(c->fd);
    memset(c, 0, sizeof(*c));
    c->fd = -1;
    c->state = CONN_FREE;
}

static void conn_flush(Conn *c) {
    while (c->state == CONN_OUT && c->out_off < c->out_len) {
        ssize_t n = send(c->fd, c->out + c->out_off, c->out_len - c->out_off, 0);
        if (n > 0) {
            c->out_off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        conn_close(c);
        return;
    }
    if (c->state == CONN_OUT && c->out_off >= c->out_len) {
        conn_close(c);
    }
}

static void conn_reply_text(Conn *c, const char *text) {
    size_t len = strlen(text);
    if (len > sizeof(c->out)) len = sizeof(c->out);
    memcpy(c->out, text, len);
    c->out_len = len;
    c->out_off = 0u;
    c->state = CONN_OUT;
    conn_flush(c);
}

static int queue_push(int conn, int cmd) {
    if (g_launch.qcount >= PINSHOT_LAUNCH_QUEUE_CAP) return 0;
    g_launch.queue[g_launch.qtail] = (QueueItem){.conn = conn, .cmd = cmd};
    g_launch.qtail = (g_launch.qtail + 1u) % PINSHOT_LAUNCH_QUEUE_CAP;
    g_launch.qcount += 1u;
    return 1;
}

static QueueItem queue_pop(void) {
    QueueItem item = g_launch.queue[g_launch.qhead];
    g_launch.qhead = (g_launch.qhead + 1u) % PINSHOT_LAUNCH_QUEUE_CAP;
    g_launch.qcount -= 1u;
    return item;
}

static int fd_alive(int fd) {
    char byte = 0;
    for (;;) {
        ssize_t n = recv(fd, &byte, 1u, MSG_PEEK | MSG_DONTWAIT);
        if (n > 0) return 1;
        if (n == 0) return 0;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return 1;
        return 0;
    }
}

static void handle_line(Conn *c, int idx, char *line) {
    if (strcmp(line, "Ping") == 0) {
        conn_reply_text(c, "OK Ping\n");
        return;
    }
    int cmd = parse_command(line);
    if (cmd == 0) {
        conn_reply_text(c, "ERR unknown-command\n");
        return;
    }
    if (!queue_push(idx, cmd)) {
        conn_reply_text(c, "ERR busy\n");
        return;
    }
    c->cmd = cmd;
    c->state = CONN_QUEUED;
}

static void conn_read(Conn *c, int idx, long long now) {
    if (c->state != CONN_READING) return;
    if (now >= c->deadline_ms) {
        conn_close(c);
        return;
    }
    for (;;) {
        if (c->len + 1u >= sizeof(c->buf)) {
            conn_reply_text(c, "ERR bad-request\n");
            return;
        }
        ssize_t n = recv(c->fd, c->buf + c->len, sizeof(c->buf) - 1u - c->len, 0);
        if (n > 0) {
            c->len += (size_t)n;
            c->buf[c->len] = '\0';
            char *nl = memchr(c->buf, '\n', c->len);
            if (nl) {
                size_t line_len = (size_t)(nl - c->buf);
                if (line_len + 1u != c->len) {
                    conn_reply_text(c, "ERR bad-request\n");
                    return;
                }
                for (size_t i = 0u; i < line_len; i++) {
                    if (c->buf[i] == '\r' || c->buf[i] == '\0') {
                        conn_reply_text(c, "ERR bad-request\n");
                        return;
                    }
                }
                c->buf[line_len] = '\0';
                c->len = line_len;
                handle_line(c, idx, c->buf);
                return;
            }
            if (memchr(c->buf, '\0', c->len) != NULL || memchr(c->buf, '\r', c->len) != NULL) {
                conn_reply_text(c, "ERR bad-request\n");
                return;
            }
            continue;
        }
        if (n == 0) {
            conn_close(c);
            return;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return;
        conn_close(c);
        return;
    }
}

static void accept_pending(long long now) {
    for (size_t batch = 0u; batch < PINSHOT_LAUNCH_ACCEPT_BATCH; batch++) {
        int cfd = accept(g_launch.listen_fd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            return;
        }
        if (set_nonblocking(cfd) != 0) {
            close(cfd);
            continue;
        }
        if (set_cloexec(cfd) != 0) {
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
        for (size_t i = 0u; i < PINSHOT_LAUNCH_MAX_CONNS; i++) {
            if (g_launch.conns[i].state == CONN_FREE) {
                slot = (int)i;
                break;
            }
        }
        if (slot < 0) {
            send_small_now(cfd, "ERR busy\n");
            close(cfd);
            continue;
        }
        Conn *c = &g_launch.conns[slot];
        memset(c, 0, sizeof(*c));
        c->fd = cfd;
        c->state = CONN_READING;
        c->deadline_ms = now + PINSHOT_LAUNCH_READ_TIMEOUT_MS;
    }
}

static void close_conns(void) {
    for (size_t i = 0u; i < PINSHOT_LAUNCH_MAX_CONNS; i++) {
        if (g_launch.conns[i].state != CONN_FREE) conn_close(&g_launch.conns[i]);
    }
}

static void reset_launch(void) {
    memset(&g_launch, 0, sizeof(g_launch));
    g_launch.lock_fd = -1;
    g_launch.listen_fd = -1;
    g_launch.surfaced_conn = -1;
    for (size_t i = 0u; i < PINSHOT_LAUNCH_MAX_CONNS; i++) {
        g_launch.conns[i].fd = -1;
    }
}

static void watch_ctx_free(WatchCancelCtx *ctx) {
    if (ctx == NULL) return;
    pthread_mutex_destroy(&ctx->mu);
    pthread_cond_destroy(&ctx->cv);
    free(ctx);
}

// Watches a dup of the listening socket on a private serial GCD queue so every
// suspend/resume/cancel transition is serialized. The source suspends itself after
// posting one wakeup and stays suspended until pinshot_launch_poll() drains accept().
static int watch_install(int lfd) {
    PinshotWakeupFn wakeup = (PinshotWakeupFn)dlsym(RTLD_DEFAULT, "pinshot_ui_post_wakeup");
    if (wakeup == NULL) return 0;
    if (g_watch_queue == NULL) {
        g_watch_queue = dispatch_queue_create("com.pinshot.launch-watch", DISPATCH_QUEUE_SERIAL);
        if (g_watch_queue == NULL) return 0;
    }
    int wfd = dup(lfd);
    if (wfd < 0) return 0;
    (void)set_cloexec(wfd);

    WatchCancelCtx *ctx = (WatchCancelCtx *)calloc(1u, sizeof(*ctx));
    if (ctx == NULL) {
        close(wfd);
        return 0;
    }
    ctx->fd = wfd;
    if (pthread_mutex_init(&ctx->mu, NULL) != 0) {
        free(ctx);
        close(wfd);
        return 0;
    }
    if (pthread_cond_init(&ctx->cv, NULL) != 0) {
        pthread_mutex_destroy(&ctx->mu);
        free(ctx);
        close(wfd);
        return 0;
    }

    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                   (uintptr_t)wfd, 0u, g_watch_queue);
    if (src == NULL) {
        watch_ctx_free(ctx);
        close(wfd);
        return 0;
    }

    atomic_store(&g_watch_suspended, 0);
    g_watch_src = src;
    g_watch_ctx = ctx;
    g_watch_wakeup = wakeup;
    dispatch_source_set_event_handler(src, ^{
        if (atomic_exchange(&g_watch_suspended, 1) == 0) {
            dispatch_suspend(src);
            if (g_watch_wakeup != NULL) {
                g_watch_wakeup();
            }
        }
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(ctx->fd);
        pthread_mutex_lock(&ctx->mu);
        ctx->closed = 1;
        pthread_cond_signal(&ctx->cv);
        pthread_mutex_unlock(&ctx->mu);
    });
    dispatch_resume(src);
    return 1;
}

static void watch_rearm(void) {
    dispatch_source_t src = g_watch_src;
    if (src == NULL || g_watch_queue == NULL) return;
    if (atomic_load(&g_watch_suspended) == 0) return;
    dispatch_sync(g_watch_queue, ^{
        if (atomic_exchange(&g_watch_suspended, 0) != 0) {
            dispatch_resume(src);
        }
    });
}

static void watch_teardown(void) {
    dispatch_source_t src = g_watch_src;
    WatchCancelCtx *ctx = g_watch_ctx;
    g_watch_src = NULL;
    g_watch_ctx = NULL;
    if (src == NULL) {
        watch_ctx_free(ctx);
        return;
    }
    dispatch_sync(g_watch_queue, ^{
        dispatch_source_cancel(src);
        // Never release a suspended source: cancel, then balance any outstanding suspend.
        if (atomic_exchange(&g_watch_suspended, 0) != 0) {
            dispatch_resume(src);
        }
    });
    if (ctx != NULL) {
        pthread_mutex_lock(&ctx->mu);
        while (!ctx->closed) {
            pthread_cond_wait(&ctx->cv, &ctx->mu);
        }
        pthread_mutex_unlock(&ctx->mu);
    }
    dispatch_release(src);
    atomic_store(&g_watch_suspended, 0);
    g_watch_wakeup = NULL;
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

static int32_t setup_server(int lock_fd, const char *dir_path, const char *sock_path, int command) {
    struct stat existing;
    if (lstat(sock_path, &existing) == 0) {
        if (!S_ISSOCK(existing.st_mode) || existing.st_uid != geteuid()) {
            return PINSHOT_LAUNCH_ERR_PATH;
        }
        int live = probe_existing_socket(sock_path);
        if (live != 0) {
            return PINSHOT_LAUNCH_ERR_PATH;
        }
        if (!same_existing_entry(sock_path, &existing)) {
            return PINSHOT_LAUNCH_ERR_PATH;
        }
        if (unlink(sock_path) != 0) {
            return PINSHOT_LAUNCH_ERR_PATH;
        }
    } else if (errno != ENOENT) {
        return PINSHOT_LAUNCH_ERR_PATH;
    }

    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0) return PINSHOT_LAUNCH_ERR_SETUP;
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
        return PINSHOT_LAUNCH_ERR_SETUP;
    }

    struct stat own;
    if (lstat(sock_path, &own) != 0 || !S_ISSOCK(own.st_mode) || own.st_uid != geteuid()) {
        close(lfd);
        return PINSHOT_LAUNCH_ERR_PATH;
    }
    if (listen(lfd, (int)PINSHOT_LAUNCH_MAX_CONNS) != 0) {
        close(lfd);
        if (same_existing_entry(sock_path, &own)) unlink(sock_path);
        return PINSHOT_LAUNCH_ERR_SETUP;
    }
    if (set_nonblocking(lfd) != 0) {
        close(lfd);
        if (same_existing_entry(sock_path, &own)) unlink(sock_path);
        return PINSHOT_LAUNCH_ERR_SETUP;
    }

    reset_launch();
    g_launch.running = 1;
    g_launch.lock_fd = lock_fd;
    g_launch.listen_fd = lfd;
    g_launch.sock_dev = own.st_dev;
    g_launch.sock_ino = own.st_ino;
    strlcpy(g_launch.dir_path, dir_path, sizeof(g_launch.dir_path));
    strlcpy(g_launch.sock_path, sock_path, sizeof(g_launch.sock_path));
    if (command != PINSHOT_LAUNCH_CMD_NONE) {
        if (!queue_push(-1, command)) {
            close(lfd);
            if (same_existing_entry(sock_path, &own)) unlink(sock_path);
            reset_launch();
            return PINSHOT_LAUNCH_ERR_SETUP;
        }
    }
    (void)watch_install(lfd);
    return 1;
}

static int32_t client_try(const char *sock_path, int command, long long deadline) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return PINSHOT_LAUNCH_ERR_SETUP;
    (void)set_cloexec(fd);
    set_nosigpipe(fd);
    if (set_nonblocking(fd) != 0) {
        close(fd);
        return PINSHOT_LAUNCH_ERR_SETUP;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));

    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc != 0) {
        int err = errno;
        if (err == EINPROGRESS || err == EAGAIN) {
            for (;;) {
                long long left = deadline - now_ms();
                if (left <= 0) {
                    close(fd);
                    return PINSHOT_LAUNCH_ERR_DELIVERY;
                }
                struct pollfd pfd = {.fd = fd, .events = POLLOUT};
                int pr = poll(&pfd, 1, (int)left);
                if (pr < 0 && errno == EINTR) continue;
                if (pr <= 0) {
                    close(fd);
                    return PINSHOT_LAUNCH_ERR_DELIVERY;
                }
                int so_err = 0;
                socklen_t slen = sizeof(so_err);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) != 0) so_err = errno;
                if (so_err == 0) break;
                close(fd);
                if (so_err == EAGAIN || so_err == EINPROGRESS) {
                    usleep(10 * 1000);
                    return 1000; // retryable: not connected yet
                }
                if (so_err == ENOENT || so_err == ECONNREFUSED || so_err == EINTR) {
                    usleep(10 * 1000);
                    return 1000; // retryable: server not ready/stopping
                }
                return PINSHOT_LAUNCH_ERR_PATH;
            }
        } else if (err == EINTR || err == ENOENT || err == ECONNREFUSED) {
            close(fd);
            usleep(10 * 1000);
            return 1000; // retryable
        } else {
            close(fd);
            return PINSHOT_LAUNCH_ERR_PATH;
        }
    }

    if (!peer_matches(fd)) {
        close(fd);
        return PINSHOT_LAUNCH_ERR_REJECTED;
    }

    char request[PINSHOT_LAUNCH_LINE_CAP];
    if (command == PINSHOT_LAUNCH_CMD_NONE) {
        strcpy(request, "Ping\n");
    } else {
        int wrote = snprintf(request, sizeof(request), "%s\n", command_name(command));
        if (wrote <= 0 || (size_t)wrote >= sizeof(request)) {
            close(fd);
            return PINSHOT_LAUNCH_ERR_ARGS;
        }
    }
    size_t req_len = strlen(request);
    size_t off = 0u;
    while (off < req_len) {
        long long left = deadline - now_ms();
        if (left <= 0) {
            close(fd);
            return PINSHOT_LAUNCH_ERR_DELIVERY;
        }
        struct pollfd pfd = {.fd = fd, .events = POLLOUT};
        int pr = poll(&pfd, 1, (int)left);
        if (pr < 0 && errno == EINTR) continue;
        if (pr <= 0) {
            close(fd);
            return PINSHOT_LAUNCH_ERR_DELIVERY;
        }
        ssize_t n = send(fd, request + off, req_len - off, 0);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        close(fd);
        return PINSHOT_LAUNCH_ERR_DELIVERY;
    }

    char reply[PINSHOT_LAUNCH_LINE_CAP];
    size_t used = 0u;
    for (;;) {
        long long left = deadline - now_ms();
        if (left <= 0) {
            close(fd);
            return PINSHOT_LAUNCH_ERR_DELIVERY;
        }
        struct pollfd pfd = {.fd = fd, .events = POLLIN};
        int pr = poll(&pfd, 1, (int)left);
        if (pr < 0 && errno == EINTR) continue;
        if (pr <= 0) {
            close(fd);
            return PINSHOT_LAUNCH_ERR_DELIVERY;
        }
        char ch = 0;
        ssize_t n = recv(fd, &ch, 1u, 0);
        if (n > 0) {
            if (ch == '\n') {
                reply[used] = '\0';
                break;
            }
            if (ch == '\r' || ch == '\0' || used + 1u >= sizeof(reply)) {
                close(fd);
                return PINSHOT_LAUNCH_ERR_REJECTED;
            }
            reply[used++] = ch;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        close(fd);
        return PINSHOT_LAUNCH_ERR_DELIVERY;
    }
    close(fd);

    char expected[PINSHOT_LAUNCH_OUT_CAP];
    const char *expected_name = command == PINSHOT_LAUNCH_CMD_NONE ? "Ping" : command_name(command);
    int expected_n = snprintf(expected, sizeof(expected), "OK %s", expected_name);
    if (expected_n > 0 && (size_t)expected_n < sizeof(expected) && strcmp(reply, expected) == 0) {
        return 0;
    }
    if (strncmp(reply, "ERR", 3u) == 0) {
        return PINSHOT_LAUNCH_ERR_REJECTED;
    }
    return PINSHOT_LAUNCH_ERR_DELIVERY;
}

static int32_t elect_or_send(const char *dir_path, int32_t command, long long deadline) {
    char lock_path[PATH_MAX];
    char sock_path[PATH_MAX];
    int n1 = snprintf(lock_path, sizeof(lock_path), "%s/launch.lock", dir_path);
    int n2 = snprintf(sock_path, sizeof(sock_path), "%s/launch.sock", dir_path);
    if (n1 <= 0 || (size_t)n1 >= sizeof(lock_path) || n2 <= 0 || (size_t)n2 >= sizeof(sock_path)) {
        return PINSHOT_LAUNCH_ERR_ARGS;
    }

    for (;;) {
        int lock_fd = open(lock_path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (lock_fd < 0) return PINSHOT_LAUNCH_ERR_SETUP;
        struct stat lock_st;
        if (fstat(lock_fd, &lock_st) != 0 || !S_ISREG(lock_st.st_mode) ||
            lock_st.st_uid != geteuid() || lock_st.st_nlink != 1 ||
            (lock_st.st_mode & 0077u) != 0u) {
            close(lock_fd);
            return PINSHOT_LAUNCH_ERR_PATH;
        }

        if (flock(lock_fd, LOCK_EX | LOCK_NB) == 0) {
            int32_t started = setup_server(lock_fd, dir_path, sock_path, (int)command);
            if (started == 1) return 1;
            close(lock_fd);
            return started;
        }
        int err = errno;
        close(lock_fd);
        if (err != EWOULDBLOCK && err != EAGAIN) return PINSHOT_LAUNCH_ERR_SETUP;

        if (now_ms() >= deadline) return PINSHOT_LAUNCH_ERR_DELIVERY;
        int32_t forwarded = client_try(sock_path, (int)command, deadline);
        if (forwarded == 1000) {
            if (now_ms() >= deadline) return PINSHOT_LAUNCH_ERR_DELIVERY;
            continue;
        }
        return forwarded;
    }
}

int32_t pinshot_launch_start(const uint8_t *dir, size_t dir_len, int32_t command) {
    if (command < 0 || (command > PINSHOT_LAUNCH_CMD_COMMAND && !valid_keys(command))) return PINSHOT_LAUNCH_ERR_ARGS;
    if (dir_len > 0u && dir == NULL) return PINSHOT_LAUNCH_ERR_ARGS;

    char dir_path[PATH_MAX];
    int prepared = ensure_private_dir(dir, dir_len, dir_path, sizeof(dir_path));
    if (prepared != 0) return (int32_t)prepared;

    if (g_launch.running) {
        if (strcmp(g_launch.dir_path, dir_path) != 0) return PINSHOT_LAUNCH_ERR_ARGS;
        if (command != PINSHOT_LAUNCH_CMD_NONE) {
            if (!queue_push(-1, command)) return PINSHOT_LAUNCH_ERR_SETUP;
        }
        return 1;
    }

    // A shared lock covers owner election through the matching receipt.
    // An exiting owner can only remove its listener between deliveries.
    long long deadline = now_ms() + PINSHOT_LAUNCH_CLIENT_TIMEOUT_MS;
    int gate = open(dir_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (gate < 0) return PINSHOT_LAUNCH_ERR_SETUP;
    while (flock(gate, LOCK_SH | LOCK_NB) != 0) {
        if ((errno != EWOULDBLOCK && errno != EINTR) || now_ms() >= deadline) {
            close(gate);
            return PINSHOT_LAUNCH_ERR_DELIVERY;
        }
        usleep(1000);
    }
    int32_t result = elect_or_send(dir_path, command, deadline);
    close(gate);
    return result;
}

int32_t pinshot_launch_poll(void) {
    if (!g_launch.running) return PINSHOT_LAUNCH_CMD_NONE;
    long long now = now_ms();
    accept_pending(now);
    watch_rearm();
    for (size_t i = 0u; i < PINSHOT_LAUNCH_MAX_CONNS; i++) {
        Conn *c = &g_launch.conns[i];
        if (c->state == CONN_READING) {
            conn_read(c, (int)i, now);
        } else if (c->state == CONN_OUT) {
            conn_flush(c);
        }
    }
    if (g_launch.surfaced_cmd != PINSHOT_LAUNCH_CMD_NONE) return PINSHOT_LAUNCH_CMD_NONE;

    while (g_launch.qcount > 0u) {
        QueueItem item = queue_pop();
        if (item.conn >= 0) {
            Conn *c = &g_launch.conns[item.conn];
            if (c->state != CONN_QUEUED) continue;
            if (!fd_alive(c->fd)) {
                conn_close(c);
                continue;
            }
            c->state = CONN_SURFACED;
        }
        g_launch.surfaced_cmd = item.cmd;
        g_launch.surfaced_conn = item.conn;
        return item.cmd;
    }
    return PINSHOT_LAUNCH_CMD_NONE;
}

void pinshot_launch_reply(int32_t accepted) {
    if (!g_launch.running || g_launch.surfaced_cmd == PINSHOT_LAUNCH_CMD_NONE) return;
    int cmd = g_launch.surfaced_cmd;
    int ci = g_launch.surfaced_conn;
    g_launch.surfaced_cmd = PINSHOT_LAUNCH_CMD_NONE;
    g_launch.surfaced_conn = -1;
    if (ci < 0) return;
    Conn *c = &g_launch.conns[ci];
    if (c->state != CONN_SURFACED) return;
    if (accepted != 0) {
        char ok[PINSHOT_LAUNCH_OUT_CAP];
        snprintf(ok, sizeof(ok), "OK %s\n", command_name(cmd));
        conn_reply_text(c, ok);
    } else {
        conn_reply_text(c, "ERR rejected\n");
    }
}

void pinshot_launch_stop(void) {
    if (!g_launch.running) return;
    watch_teardown();
    close_conns();
    if (g_launch.listen_fd >= 0) close(g_launch.listen_fd);
    if (same_socket(g_launch.sock_path, g_launch.sock_dev, g_launch.sock_ino)) {
        (void)unlink(g_launch.sock_path);
    }
    if (g_launch.lock_fd >= 0) close(g_launch.lock_fd);
    reset_launch();
}

// Called only on the UI thread after the Blood queue and window set are empty.
int32_t pinshot_launch_stop_idle(void) {
    if (!g_launch.running) return 1;
    if (g_launch.qcount || g_launch.surfaced_cmd) return 0;
    int gate = open(g_launch.dir_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (gate >= 0 && flock(gate, LOCK_EX | LOCK_NB) != 0) {
        int busy = errno == EWOULDBLOCK || errno == EINTR;
        close(gate);
        if (busy) return 0;
        gate = -1;
    }
    pinshot_launch_stop();
    if (gate >= 0) close(gate);
    return 1;
}
