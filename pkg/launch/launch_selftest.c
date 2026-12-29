// Offline multi-process self-test for the Pinshot launch channel.
// It starts no windows, never captures the screen and never touches the clipboard.

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

int32_t pinshot_launch_start(const uint8_t *dir, size_t dir_len, int32_t command);
int32_t pinshot_launch_poll(void);
void pinshot_launch_reply(int32_t accepted);
void pinshot_launch_stop(void);

static long long now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (long long)ts.tv_sec * 1000LL + (long long)(ts.tv_nsec / 1000000LL);
}

static void die(const char *what) {
    fprintf(stderr, "selftest failed: %s (errno=%d)\n", what, errno);
    exit(1);
}

static void check(int condition, const char *what) {
    if (!condition) die(what);
}

static void write_all(int fd, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    size_t off = 0u;
    while (off < len) {
        ssize_t n = write(fd, p + off, len - off);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        die("write");
    }
}

static int read_exact_timeout(int fd, void *data, size_t len, long long deadline) {
    uint8_t *p = (uint8_t *)data;
    size_t off = 0u;
    while (off < len) {
        long long left = deadline - now_ms();
        if (left <= 0) return 0;
        struct pollfd pfd = {.fd = fd, .events = POLLIN};
        int rc = poll(&pfd, 1, (int)(left > 50 ? 50 : left));
        if (rc < 0 && errno == EINTR) continue;
        if (rc == 0) continue;
        if (rc < 0) die("poll read");
        ssize_t n = read(fd, p + off, len - off);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n == 0) return 0;
        die("read");
    }
    return 1;
}

static int32_t read_i32_timeout(int fd, int timeout_ms, int *ok) {
    int32_t value = 0;
    *ok = read_exact_timeout(fd, &value, sizeof(value), now_ms() + timeout_ms);
    return value;
}

static int set_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

typedef struct ServerProc {
    pid_t pid;
    int ctl_w;
    int ev_r;
} ServerProc;

static void server_child(int ctl_r, int ev_w, const char *dir, int command) {
    (void)set_nonblocking(ctl_r);
    int32_t started = pinshot_launch_start((const uint8_t *)dir, strlen(dir), command);
    if (started != 1) {
        char fail = 'F';
        write_all(ev_w, &fail, 1u);
        _exit(10);
    }
    char ready = 'R';
    write_all(ev_w, &ready, 1u);
    int waiting = 0;
    for (;;) {
        char ctl = 0;
        while (read(ctl_r, &ctl, 1u) == 1) {
            if (ctl == 'Q') {
                pinshot_launch_stop();
                _exit(0);
            }
            if (waiting != 0) {
                pinshot_launch_reply(ctl == 'A' ? 1 : 0);
                waiting = 0;
            }
        }
        int cmd = pinshot_launch_poll();
        if (cmd > 0) {
            waiting = cmd;
            char event = (char)('0' + cmd);
            write_all(ev_w, &event, 1u);
        }
        usleep(2000);
    }
}

static ServerProc server_spawn(const char *dir, int command) {
    int ctl[2];
    int ev[2];
    if (pipe(ctl) != 0 || pipe(ev) != 0) die("pipe");
    pid_t pid = fork();
    if (pid < 0) die("fork");
    if (pid == 0) {
        close(ctl[1]);
        close(ev[0]);
        server_child(ctl[0], ev[1], dir, command);
        _exit(0);
    }
    close(ctl[0]);
    close(ev[1]);
    return (ServerProc){.pid = pid, .ctl_w = ctl[1], .ev_r = ev[0]};
}

static void server_wait_ready(ServerProc *s) {
    char ch = 0;
    if (!read_exact_timeout(s->ev_r, &ch, 1u, now_ms() + 3000) || ch != 'R') {
        die("server did not become ready");
    }
}

static int server_wait_event(ServerProc *s, int timeout_ms) {
    char ch = 0;
    if (!read_exact_timeout(s->ev_r, &ch, 1u, now_ms() + timeout_ms)) return 0;
    if (ch >= '1' && ch <= '4') return (int)(ch - '0');
    die("unexpected server event");
    return -1;
}

static void server_control(ServerProc *s, char ctl) {
    write_all(s->ctl_w, &ctl, 1u);
}

static void server_wait_exit(ServerProc *s) {
    int status = 0;
    if (waitpid(s->pid, &status, 0) < 0) die("waitpid server");
    close(s->ctl_w);
    close(s->ev_r);
    check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "server exit status");
}

static void server_stop(ServerProc *s) {
    server_control(s, 'Q');
    server_wait_exit(s);
}

static void server_kill(ServerProc *s) {
    kill(s->pid, SIGKILL);
    int status = 0;
    if (waitpid(s->pid, &status, 0) < 0) die("waitpid killed server");
    close(s->ctl_w);
    close(s->ev_r);
}

typedef struct ClientProc {
    pid_t pid;
    int fd;
} ClientProc;

static ClientProc client_spawn(const char *dir, int command) {
    int p[2];
    if (pipe(p) != 0) die("pipe client");
    pid_t pid = fork();
    if (pid < 0) die("fork client");
    if (pid == 0) {
        close(p[0]);
        int32_t result = pinshot_launch_start((const uint8_t *)dir, strlen(dir), command);
        write_all(p[1], &result, sizeof(result));
        _exit(0);
    }
    close(p[1]);
    return (ClientProc){.pid = pid, .fd = p[0]};
}

static int32_t client_wait(ClientProc *c, int timeout_ms) {
    int ok = 0;
    int32_t result = read_i32_timeout(c->fd, timeout_ms, &ok);
    check(ok, "client result timeout");
    close(c->fd);
    int status = 0;
    if (waitpid(c->pid, &status, 0) < 0) die("waitpid client");
    check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "client child status");
    return result;
}

static int32_t client_sync(const char *dir, int command) {
    ClientProc c = client_spawn(dir, command);
    return client_wait(&c, 5000);
}

static void roundtrip(ServerProc *s, const char *dir, int command, int accept, int32_t want) {
    ClientProc c = client_spawn(dir, command);
    int event = server_wait_event(s, 2500);
    check(event == command, "command surfaced");
    server_control(s, accept ? 'A' : 'R');
    int32_t result = client_wait(&c, 2500);
    check(result == want, "client ack result");
}

static void make_subdir(const char *root, const char *name, char *out, size_t cap) {
    int n = snprintf(out, cap, "%s/%s", root, name);
    if (n <= 0 || (size_t)n >= cap) die("subdir path");
    if (mkdir(out, 0700) != 0 && errno != EEXIST) die("mkdir subdir");
}

static void socket_path_for(const char *dir, char *out, size_t cap) {
    int n = snprintf(out, cap, "%s/launch.sock", dir);
    if (n <= 0 || (size_t)n >= cap) die("socket path");
}

// Raw client used both in-process (same executable) and via exec (intruder copy).
static int raw_send_recv(const char *sock_path, const char *message, char *out, size_t cap) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    char line[160];
    int n = snprintf(line, sizeof(line), "%s\n", message);
    if (n <= 0 || (size_t)n >= sizeof(line)) {
        close(fd);
        return -1;
    }
    write_all(fd, line, (size_t)n);
    size_t used = 0u;
    while (used + 1u < cap) {
        char ch = 0;
        int ok = read_exact_timeout(fd, &ch, 1u, now_ms() + 2000);
        if (!ok) {
            close(fd);
            return -1;
        }
        if (ch == '\n') {
            out[used] = '\0';
            close(fd);
            return 0;
        }
        if (ch == '\r' || ch == '\0') break;
        out[used++] = ch;
    }
    out[used] = '\0';
    close(fd);
    return -1;
}

static int run_exec_capture(const char *exe, char *const argv[], char *out, size_t cap) {
    int p[2];
    if (pipe(p) != 0) die("pipe exec");
    pid_t pid = fork();
    if (pid < 0) die("fork exec");
    if (pid == 0) {
        close(p[0]);
        if (dup2(p[1], STDOUT_FILENO) < 0) _exit(127);
        if (dup2(p[1], STDERR_FILENO) < 0) _exit(127);
        close(p[1]);
        execv(exe, argv);
        _exit(127);
    }
    close(p[1]);
    size_t used = 0u;
    while (used + 1u < cap) {
        long long left = now_ms() + 3000 - now_ms();
        if (left <= 0) break;
        struct pollfd pfd = {.fd = p[0], .events = POLLIN};
        int rc = poll(&pfd, 1, (int)left);
        if (rc < 0 && errno == EINTR) continue;
        if (rc <= 0) break;
        ssize_t n = read(p[0], out + used, cap - 1u - used);
        if (n > 0) {
            used += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        break;
    }
    out[used] = '\0';
    close(p[0]);
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) die("waitpid exec");
    return status;
}

static void test_basic(const char *root) {
    char dir[PATH_MAX];
    make_subdir(root, "basic", dir, sizeof(dir));

    check(pinshot_launch_start((const uint8_t *)dir, strlen(dir), 9) == -1, "invalid command rejected");
    check(pinshot_launch_start((const uint8_t *)dir, strlen(dir), -1) == -1, "negative command rejected");
    check(pinshot_launch_start((const uint8_t *)"a\0b", 3u, 1) == -1, "NUL directory rejected");
    char too_long[PATH_MAX + 32u];
    memset(too_long, 'a', sizeof(too_long));
    check(pinshot_launch_start((const uint8_t *)too_long, sizeof(too_long), 1) == -1,
          "overlong directory rejected");

    ServerProc s = server_spawn(dir, 0);
    server_wait_ready(&s);

    roundtrip(&s, dir, 1, 1, 0);
    roundtrip(&s, dir, 2, 0, -3);
    roundtrip(&s, dir, 3, 1, 0);
    roundtrip(&s, dir, 4, 1, 0);
    check(server_wait_event(&s, 100) == 0, "no duplicate event after roundtrips");

    check(client_sync(dir, 0) == 0, "ping existing server");
    check(server_wait_event(&s, 150) == 0, "ping is not surfaced");

    ClientProc first = client_spawn(dir, 1);
    check(server_wait_event(&s, 2500) == 1, "first queued command surfaced");
    ClientProc second = client_spawn(dir, 2);
    usleep(60 * 1000);
    check(server_wait_event(&s, 100) == 0, "second command waits for reply");
    server_control(&s, 'A');
    check(client_wait(&first, 2500) == 0, "first queued command acked");
    check(server_wait_event(&s, 2500) == 2, "second command surfaces after reply");
    server_control(&s, 'A');
    check(client_wait(&second, 2500) == 0, "second queued command acked");
    check(server_wait_event(&s, 100) == 0, "queue drained");

    char sock_path[PATH_MAX];
    socket_path_for(dir, sock_path, sizeof(sock_path));
    char reply[64];
    check(raw_send_recv(sock_path, "Bogus", reply, sizeof(reply)) == 0, "raw unknown reply");
    check(strcmp(reply, "ERR unknown-command") == 0, "unknown command rejected");
    check(raw_send_recv(sock_path, "Ping", reply, sizeof(reply)) == 0, "raw ping reply");
    check(strcmp(reply, "OK Ping") == 0, "raw ping receipt");
    check(server_wait_event(&s, 150) == 0, "unknown/ping not surfaced");

    server_stop(&s);
    struct stat st;
    check(lstat(sock_path, &st) != 0 && errno == ENOENT, "socket removed on stop");

    ServerProc local = server_spawn(dir, 2);
    server_wait_ready(&local);
    check(server_wait_event(&local, 2500) == 2, "local startup command surfaced");
    server_control(&local, 'A');
    check(server_wait_event(&local, 150) == 0, "local startup command not repeated");
    server_stop(&local);
}

static void test_failure_and_takeover(const char *root) {
    char dir[PATH_MAX];
    make_subdir(root, "takeover", dir, sizeof(dir));
    char sock_path[PATH_MAX];
    socket_path_for(dir, sock_path, sizeof(sock_path));

    ServerProc s = server_spawn(dir, 0);
    server_wait_ready(&s);

    ClientProc pending = client_spawn(dir, 1);
    check(server_wait_event(&s, 2500) == 1, "pending command surfaced before crash");
    server_kill(&s);
    int32_t failed = client_wait(&pending, 2500);
    check(failed == -4, "unanswered client fails after crash");
    struct stat st;
    check(lstat(sock_path, &st) == 0 && S_ISSOCK(st.st_mode), "stale socket remains after crash");

    ServerProc replacement = server_spawn(dir, 0);
    server_wait_ready(&replacement);
    check(server_wait_event(&replacement, 150) == 0, "replacement has no replay");
    roundtrip(&replacement, dir, 1, 1, 0);

    ClientProc pending2 = client_spawn(dir, 2);
    check(server_wait_event(&replacement, 2500) == 2, "second pending surfaced");
    server_stop(&replacement);
    check(client_wait(&pending2, 2500) == -4, "stop without reply fails client");
    check(lstat(sock_path, &st) != 0 && errno == ENOENT, "graceful stop removes socket");

    // Request timeout while server is stalled: must fail, never fake success or surface later.
    char dir2[PATH_MAX];
    make_subdir(root, "timeout", dir2, sizeof(dir2));
    ServerProc stalled = server_spawn(dir2, 0);
    server_wait_ready(&stalled);
    check(kill(stalled.pid, SIGSTOP) == 0, "sigstop server");
    ClientProc timed = client_spawn(dir2, 1);
    check(client_wait(&timed, 4500) == -4, "timeout returns delivery failure");
    check(kill(stalled.pid, SIGCONT) == 0, "sigcont server");
    usleep(120 * 1000);
    check(server_wait_event(&stalled, 300) == 0, "timed-out command not surfaced after resume");
    check(client_sync(dir2, 0) == 0, "server still answers after timeout");
    server_stop(&stalled);
}

static void test_concurrent_cold_start(const char *root) {
    char dir[PATH_MAX];
    make_subdir(root, "concurrent", dir, sizeof(dir));

    int barrier[2];
    if (pipe(barrier) != 0) die("pipe barrier");
    int result_pipes[4][2];
    pid_t pids[4];
    for (int i = 0; i < 4; i++) {
        if (pipe(result_pipes[i]) != 0) die("pipe racer");
    }
    for (int i = 0; i < 4; i++) {
        pid_t pid = fork();
        if (pid < 0) die("fork racer");
        if (pid == 0) {
            close(barrier[1]);
            for (int j = 0; j < 4; j++) {
                close(result_pipes[j][0]);
                if (j != i) close(result_pipes[j][1]);
            }
            char go = 0;
            if (read(barrier[0], &go, 1u) != 1) _exit(11);
            close(barrier[0]);
            int32_t result = pinshot_launch_start((const uint8_t *)dir, strlen(dir), 1);
            if (result == 1) {
                int accepted = 0;
                long long end = now_ms() + 4000;
                while (accepted < 4 && now_ms() < end) {
                    int cmd = pinshot_launch_poll();
                    if (cmd > 0) {
                        pinshot_launch_reply(1);
                        accepted += 1;
                    }
                    usleep(1000);
                }
                pinshot_launch_stop();
                result = accepted == 4 ? 1 : -99;
            }
            write_all(result_pipes[i][1], &result, sizeof(result));
            close(result_pipes[i][1]);
            _exit(0);
        }
        pids[i] = pid;
    }
    close(barrier[0]);
    for (int i = 0; i < 4; i++) close(result_pipes[i][1]);
    char go[4] = {'g', 'o', 'g', 'o'};
    write_all(barrier[1], go, sizeof(go));
    close(barrier[1]);

    int owners = 0;
    int forwarded = 0;
    for (int i = 0; i < 4; i++) {
        int ok = 0;
        int32_t result = read_i32_timeout(result_pipes[i][0], 6000, &ok);
        check(ok, "racer result timeout");
        close(result_pipes[i][0]);
        int status = 0;
        if (waitpid(pids[i], &status, 0) < 0) die("waitpid racer");
        check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "racer child status");
        if (result == 1) owners += 1;
        else if (result == 0) forwarded += 1;
        else {
            fprintf(stderr, "unexpected racer result %d\n", (int)result);
            die("racer result");
        }
    }
    check(owners == 1 && forwarded == 3, "one owner and three forwarded starts");
    char sock_path[PATH_MAX];
    socket_path_for(dir, sock_path, sizeof(sock_path));
    struct stat st;
    check(lstat(sock_path, &st) != 0 && errno == ENOENT, "racer owner cleaned socket");
}

static void test_path_safety(const char *root) {
    // Group/other permissions on the directory are rejected.
    char loose[PATH_MAX];
    make_subdir(root, "loose", loose, sizeof(loose));
    check(chmod(loose, 0755) == 0, "chmod loose dir");
    check(pinshot_launch_start((const uint8_t *)loose, strlen(loose), 0) == -5,
          "group/other directory permissions rejected");

    char dir[PATH_MAX];
    make_subdir(root, "paths", dir, sizeof(dir));
    char sock_path[PATH_MAX];
    socket_path_for(dir, sock_path, sizeof(sock_path));

    // A regular file at the socket path is never unlinked or modified.
    int fd = open(sock_path, O_CREAT | O_WRONLY | O_TRUNC, 0600);
    if (fd < 0) die("create sentinel");
    write_all(fd, "sentinel\n", 9u);
    close(fd);
    struct stat before;
    check(lstat(sock_path, &before) == 0, "stat sentinel");
    check(pinshot_launch_start((const uint8_t *)dir, strlen(dir), 0) == -5,
          "regular file at socket path rejected");
    struct stat after;
    check(lstat(sock_path, &after) == 0, "sentinel preserved");
    check(before.st_dev == after.st_dev && before.st_ino == after.st_ino, "sentinel inode unchanged");
    char content[16];
    fd = open(sock_path, O_RDONLY);
    if (fd < 0) die("open sentinel");
    ssize_t got = read(fd, content, sizeof(content) - 1u);
    close(fd);
    check(got == 9 && memcmp(content, "sentinel\n", 9u) == 0, "sentinel content unchanged");
    unlink(sock_path);

    // Lock files with group/other bits or extra hard links are rejected without chmod.
    char lock_path[PATH_MAX];
    snprintf(lock_path, sizeof(lock_path), "%s/launch.lock", dir);
    fd = open(lock_path, O_CREAT | O_WRONLY | O_TRUNC, 0644);
    if (fd < 0) die("create loose lock");
    close(fd);
    check(chmod(lock_path, 0644) == 0, "chmod loose lock");
    check(pinshot_launch_start((const uint8_t *)dir, strlen(dir), 0) == -5,
          "loose lock permissions rejected");
    struct stat lock_st;
    check(lstat(lock_path, &lock_st) == 0 && (lock_st.st_mode & 0777) == 0644, "lock mode untouched");
    check(chmod(lock_path, 0600) == 0, "chmod lock back");
    char link_path[PATH_MAX];
    snprintf(link_path, sizeof(link_path), "%s/launch.lock.link", dir);
    check(link(lock_path, link_path) == 0, "hardlink lock");
    check(pinshot_launch_start((const uint8_t *)dir, strlen(dir), 0) == -5,
          "multi-link lock rejected");
    unlink(link_path);
    unlink(lock_path);

    ServerProc s = server_spawn(dir, 0);
    server_wait_ready(&s);
    check(unlink(sock_path) == 0, "unlink socket while running");
    fd = open(sock_path, O_CREAT | O_WRONLY | O_TRUNC, 0600);
    if (fd < 0) die("create replaced socket file");
    write_all(fd, "replaced\n", 9u);
    close(fd);
    server_stop(&s);
    check(lstat(sock_path, &after) == 0 && (after.st_mode & S_IFMT) == S_IFREG,
          "stop preserves replaced regular file");
    fd = open(sock_path, O_RDONLY);
    if (fd < 0) die("open replaced file");
    got = read(fd, content, sizeof(content) - 1u);
    close(fd);
    check(got == 9 && memcmp(content, "replaced\n", 9u) == 0, "replaced file content preserved");
    unlink(sock_path);
}

static void test_peer_identity(const char *root, const char *intruder) {
    char dir[PATH_MAX];
    make_subdir(root, "identity", dir, sizeof(dir));
    char sock_path[PATH_MAX];
    socket_path_for(dir, sock_path, sizeof(sock_path));

    ServerProc s = server_spawn(dir, 0);
    server_wait_ready(&s);

    // Same UID but a copied executable at another path is rejected by the server.
    char *raw_argv[] = {"intruder", "raw-client", sock_path, "Capture", NULL};
    char out[256];
    int status = run_exec_capture(intruder, raw_argv, out, sizeof(out));
    check(WIFEXITED(status) && WEXITSTATUS(status) == 1, "intruder raw client ran");
    check(strstr(out, "ERR unauthorized") != NULL, "server rejects copied executable peer");
    check(server_wait_event(&s, 150) == 0, "unauthorized command not surfaced");

    // The copied client also rejects the original executable as server before sending.
    char *client_argv[] = {"intruder", "client", dir, "1", NULL};
    out[0] = '\0';
    status = run_exec_capture(intruder, client_argv, out, sizeof(out));
    check(status == 0, "intruder client ran");
    check(strcmp(out, "-3\n") == 0, "copied client rejects server executable");
    check(server_wait_event(&s, 150) == 0, "rejected client command not surfaced");

    roundtrip(&s, dir, 1, 1, 0);
    server_stop(&s);
}

int main(int argc, char **argv) {
    alarm(45);

    if (argc == 4 && strcmp(argv[1], "raw-client") == 0) {
        char reply[160];
        int rc = raw_send_recv(argv[2], argv[3], reply, sizeof(reply));
        if (rc != 0) return 2;
        printf("%s\n", reply);
        return strncmp(reply, "OK", 2u) == 0 ? 0 : 1;
    }
    if (argc == 4 && strcmp(argv[1], "client") == 0) {
        int command = atoi(argv[3]);
        int32_t result = pinshot_launch_start((const uint8_t *)argv[2], strlen(argv[2]), command);
        printf("%d\n", (int)result);
        return 0;
    }

    if (argc != 4 || strcmp(argv[1], "selftest") != 0) {
        fprintf(stderr, "usage: %s selftest <workdir> <intruder-binary>\n", argv[0]);
        return 2;
    }
    const char *root = argv[2];
    const char *intruder = argv[3];

    test_basic(root);
    test_failure_and_takeover(root);
    test_concurrent_cold_start(root);
    test_path_safety(root);
    test_peer_identity(root, intruder);

    printf("ok: launch IPC commands, rejections, timeout, crash takeover, concurrent start, path safety, peer identity\n");
    return 0;
}
