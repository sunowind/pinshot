// Exercise the production owner's idle check while a client has connected but
// not yet finished writing. This process never creates UI or handles images.
#include <assert.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

int32_t pinshot_launch_start(const uint8_t *, size_t, int32_t);
int32_t pinshot_launch_poll(void);
void pinshot_launch_reply(int32_t);
int32_t pinshot_launch_stop_idle(void);

int main(int argc, char **argv) {
    assert(argc == 2);
    const char *dir = argv[1];
    const int keys = 'G' * 256 + 'H';
    assert(pinshot_launch_start((const uint8_t *)dir, strlen(dir), keys) == 1);
    assert(!pinshot_launch_stop_idle());
    assert(pinshot_launch_poll() == keys);
    pinshot_launch_reply(1);

    int gate = open(dir, O_RDONLY | O_DIRECTORY);
    assert(gate >= 0 && flock(gate, LOCK_SH) == 0);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    int length = snprintf(addr.sun_path, sizeof(addr.sun_path), "%s/launch.sock", dir);
    assert(length > 0 && (size_t)length < sizeof(addr.sun_path));
    assert(fd >= 0 && connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    assert(write(fd, "Stand", 5) == 5);
    assert(pinshot_launch_poll() == 0);
    assert(!pinshot_launch_stop_idle());
    assert(write(fd, "alone GH\n", 9) == 9);
    assert(pinshot_launch_poll() == keys);
    pinshot_launch_reply(1);
    assert(!pinshot_launch_stop_idle());
    char reply[17];
    assert(recv(fd, reply, sizeof(reply), MSG_WAITALL) == sizeof(reply));
    assert(memcmp(reply, "OK Standalone GH\n", sizeof(reply)) == 0);
    close(fd);
    close(gate);
    assert(pinshot_launch_stop_idle());
    assert(access(addr.sun_path, F_OK) != 0);
    puts("ok: idle exit waits for partial delivery and receipt");
}
