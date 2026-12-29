// Offline probe: one long-lived process accepts fixed commands over a Unix
// domain socket, checking peer uid/pid and executable path.
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/ucred.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define IO_TIMEOUT_MS 2000
#define LINE_CAP 128

static volatile sig_atomic_t stopping;

static void on_term(int sig) {
    (void)sig;
    stopping = 1;
}

static long long now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int wait_fd(int fd, short events, long long deadline) {
    for (;;) {
        long long left = deadline - now_ms();
        if (left <= 0) return -1;
        struct pollfd pfd = {.fd = fd, .events = events};
        int rc = poll(&pfd, 1, (int)left);
        if (rc < 0 && errno == EINTR) continue;
        if (rc <= 0) return -1;
        return 0;
    }
}

static int send_all(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

static int read_line(int fd, char *out, size_t cap) {
    long long deadline = now_ms() + IO_TIMEOUT_MS;
    size_t used = 0;
    while (used + 1 < cap) {
        if (wait_fd(fd, POLLIN, deadline) != 0) return -2;
        char c;
        ssize_t n = recv(fd, &c, 1, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -2;
        if (c == '\n') {
            out[used] = '\0';
            return 0;
        }
        if (c == '\r' || c == '\0') return -1;
        out[used++] = c;
    }
    return -1;
}

static int self_path(char *out, size_t cap) {
    char raw[PATH_MAX];
    uint32_t size = (uint32_t)sizeof(raw);
    if (_NSGetExecutablePath(raw, &size) != 0) return -1;
    if (realpath(raw, out) == NULL) return -1;
    return strlen(out) < cap ? 0 : -1;
}

static int peer_identity(int fd, uid_t *uid, pid_t *pid, char *path, size_t cap) {
    struct xucred cred;
    socklen_t len = sizeof(cred);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &len) != 0) return -1;
    if (cred.cr_version != XUCRED_VERSION) return -1;
    *uid = cred.cr_uid;

    pid_t peer_pid = 0;
    len = sizeof(peer_pid);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer_pid, &len) != 0) return -1;
    if (peer_pid <= 0) return -1;
    *pid = peer_pid;

    char raw[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(peer_pid, raw, sizeof(raw)) <= 0) return -1;
    if (realpath(raw, path) == NULL) return -1;
    return strlen(path) < cap ? 0 : -1;
}

static void handle_client(int cfd, const char *expected_path, int *capture_count,
                          int *pin_count, int *seq) {
    uid_t uid = 0;
    pid_t pid = 0;
    char path[PATH_MAX];
    if (peer_identity(cfd, &uid, &pid, path, sizeof(path)) != 0 ||
        uid != geteuid() || strcmp(path, expected_path) != 0) {
        const char msg[] = "ERR unauthorized\n";
        send_all(cfd, msg, strlen(msg));
        printf("reject peer pid=%d uid=%u\n", (int)pid, (unsigned)uid);
        fflush(stdout);
        return;
    }

    char line[LINE_CAP];
    int rr = read_line(cfd, line, sizeof(line));
    const char *reply;
    char ok[128];
    if (rr != 0) {
        reply = "ERR bad-request\n";
    } else if (strcmp(line, "Capture") == 0) {
        (*capture_count)++;
        (*seq)++;
        snprintf(ok, sizeof(ok), "OK Capture pid=%d seq=%d capture=%d pin=%d\n",
                 (int)getpid(), *seq, *capture_count, *pin_count);
        reply = ok;
        printf("accept cmd=Capture peer=%d seq=%d\n", (int)pid, *seq);
    } else if (strcmp(line, "PinClipboard") == 0) {
        (*pin_count)++;
        (*seq)++;
        snprintf(ok, sizeof(ok), "OK PinClipboard pid=%d seq=%d capture=%d pin=%d\n",
                 (int)getpid(), *seq, *capture_count, *pin_count);
        reply = ok;
        printf("accept cmd=PinClipboard peer=%d seq=%d\n", (int)pid, *seq);
    } else {
        reply = "ERR unknown-command\n";
        printf("reject unknown peer=%d\n", (int)pid);
    }
    fflush(stdout);
    send_all(cfd, reply, strlen(reply));
}

// Return 1 if a live listener accepts connections, 0 if the socket is stale,
// and -1 if the path cannot be safely classified.
static int probe_existing_socket(const char *sock_path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        close(fd);
        return 1;
    }
    int err = errno;
    close(fd);
    if (err == ECONNREFUSED || err == ENOENT) return 0;
    return -1;
}

static int same_socket(const char *path, const struct stat *expected) {
    struct stat cur;
    if (lstat(path, &cur) != 0) return 0;
    return S_ISSOCK(cur.st_mode) && cur.st_dev == expected->st_dev &&
           cur.st_ino == expected->st_ino;
}

static int run_server(const char *sock_path) {
    if (strlen(sock_path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        fprintf(stderr, "socket path too long\n");
        return 2;
    }
    char expected[PATH_MAX];
    if (self_path(expected, sizeof(expected)) != 0) {
        fprintf(stderr, "cannot resolve own executable path\n");
        return 2;
    }

    char lock_path[PATH_MAX];
    int ln = snprintf(lock_path, sizeof(lock_path), "%s.lock", sock_path);
    if (ln <= 0 || (size_t)ln >= sizeof(lock_path)) {
        fprintf(stderr, "lock path too long\n");
        return 2;
    }
    int lock_fd = open(lock_path, O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
    if (lock_fd < 0) {
        perror("open lock");
        return 2;
    }
    if (flock(lock_fd, LOCK_EX | LOCK_NB) != 0) {
        int err = errno;
        close(lock_fd);
        if (err == EWOULDBLOCK || err == EAGAIN) {
            fprintf(stderr, "server already active (lock busy)\n");
            return 3;
        }
        perror("flock");
        return 2;
    }

    struct stat existing;
    if (lstat(sock_path, &existing) == 0) {
        if (!S_ISSOCK(existing.st_mode)) {
            fprintf(stderr, "path exists and is not a socket\n");
            close(lock_fd);
            return 2;
        }
        int live = probe_existing_socket(sock_path);
        if (live == 1) {
            fprintf(stderr, "server already active (socket live)\n");
            close(lock_fd);
            return 3;
        }
        if (live < 0) {
            fprintf(stderr, "cannot classify existing socket\n");
            close(lock_fd);
            return 2;
        }
        // Only remove the stale socket we classified, never a live or replaced path.
        if (!same_socket(sock_path, &existing)) {
            fprintf(stderr, "socket path changed during takeover\n");
            close(lock_fd);
            return 2;
        }
        if (unlink(sock_path) != 0) {
            perror("unlink stale");
            close(lock_fd);
            return 2;
        }
    } else if (errno != ENOENT) {
        perror("lstat");
        close(lock_fd);
        return 2;
    }

    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0) {
        perror("socket");
        close(lock_fd);
        return 2;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));

    mode_t old_mask = umask(077);
    if (bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        perror("bind");
        close(lfd);
        umask(old_mask);
        close(lock_fd);
        return 2;
    }
    umask(old_mask);
    struct stat own;
    if (lstat(sock_path, &own) != 0 || !S_ISSOCK(own.st_mode)) {
        fprintf(stderr, "bound socket not found\n");
        close(lfd);
        close(lock_fd);
        return 2;
    }
    if (listen(lfd, 8) != 0) {
        perror("listen");
        close(lfd);
        if (same_socket(sock_path, &own)) unlink(sock_path);
        close(lock_fd);
        return 2;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_term;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);

    printf("ready pid=%d exe=%s\n", (int)getpid(), expected);
    fflush(stdout);

    int capture_count = 0;
    int pin_count = 0;
    int seq = 0;
    while (!stopping) {
        struct pollfd pfd = {.fd = lfd, .events = POLLIN};
        int rc = poll(&pfd, 1, 100);
        if (rc < 0) {
            if (errno == EINTR) continue;
            perror("poll");
            break;
        }
        if (rc == 0) continue;
        int cfd = accept(lfd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR || errno == ECONNABORTED) continue;
            perror("accept");
            break;
        }
        int one = 1;
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        handle_client(cfd, expected, &capture_count, &pin_count, &seq);
        close(cfd);
    }
    close(lfd);

    if (same_socket(sock_path, &own)) {
        if (unlink(sock_path) != 0) {
            perror("unlink");
            return 2;
        }
        printf("cleanup: socket removed capture=%d pin=%d seq=%d\n",
               capture_count, pin_count, seq);
    } else {
        printf("cleanup: socket path changed; not removed capture=%d pin=%d seq=%d\n",
               capture_count, pin_count, seq);
    }
    fflush(stdout);
    close(lock_fd);
    return 0;
}

static int run_client(const char *sock_path, const char *command) {
    if (strlen(sock_path) >= sizeof(((struct sockaddr_un *)0)->sun_path) ||
        strchr(command, '\n') || strchr(command, '\r')) return 2;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket");
        return 2;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        perror("connect");
        close(fd);
        return 2;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    char msg[LINE_CAP + 2];
    int n = snprintf(msg, sizeof(msg), "%s\n", command);
    if (n <= 0 || (size_t)n >= sizeof(msg)) {
        fprintf(stderr, "command too long\n");
        close(fd);
        return 2;
    }
    if (send_all(fd, msg, (size_t)n) != 0) {
        fprintf(stderr, "send failed\n");
        close(fd);
        return 2;
    }

    char buf[256];
    if (read_line(fd, buf, sizeof(buf)) == 0) {
        puts(buf);
        close(fd);
        return strncmp(buf, "OK ", 3) == 0 ? 0 : 1;
    }
    fprintf(stderr, "no response\n");
    close(fd);
    return 2;
}

int main(int argc, char **argv) {
    // Bound the entire offline experiment, including blocking connect/accept/send.
    // The test harness owns the temporary directory even on timeout.
    alarm(15);
    if (argc == 3 && strcmp(argv[1], "server") == 0) {
        return run_server(argv[2]);
    }
    if (argc == 4 && strcmp(argv[1], "client") == 0) {
        return run_client(argv[2], argv[3]);
    }
    fprintf(stderr, "usage: %s server <socket> | client <socket> <command>\n", argv[0]);
    return 2;
}
