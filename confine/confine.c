// LD_PRELOAD shim: in a process whose executable is listed in
// CONFINE_EXECUTABLES (colon-separated absolute paths), listeners bound to
// 0.0.0.0 are bound to 127.0.0.1 instead. Every other process is unaffected.
// This is not a security boundary against root code: a direct syscall, a
// static binary or a cleared environment bypasses it.

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

typedef int (*bind_fn)(int, const struct sockaddr *, socklen_t);

static int active;
static bind_fn real_bind;

static int listed(const char *exe, const char *list)
{
    size_t length = strlen(exe);
    while (list != NULL && *list != '\0') {
        const char *end = strchr(list, ':');
        size_t entry = end != NULL ? (size_t)(end - list) : strlen(list);
        if (entry == length && strncmp(list, exe, length) == 0) {
            return 1;
        }
        list = end != NULL ? end + 1 : NULL;
    }
    return 0;
}

__attribute__((constructor)) static void init(void)
{
    char exe[256];
    ssize_t length = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
    if (length <= 0) {
        return;
    }
    exe[length] = '\0';
    active = listed(exe, getenv("CONFINE_EXECUTABLES"));
    real_bind = (bind_fn)dlsym(RTLD_NEXT, "bind");
}

__attribute__((visibility("default"))) int bind(int fd, const struct sockaddr *address, socklen_t length)
{
    if (real_bind == NULL) {
        real_bind = (bind_fn)dlsym(RTLD_NEXT, "bind");
        if (real_bind == NULL) {
            errno = ENOSYS;
            return -1;
        }
    }
    if (active && address != NULL && length >= (socklen_t)sizeof(struct sockaddr_in) &&
        address->sa_family == AF_INET) {
        struct sockaddr_in loopback;
        memcpy(&loopback, address, sizeof(loopback));
        // Port 0 is an outgoing client socket; it must keep a routable source.
        if (loopback.sin_addr.s_addr == htonl(INADDR_ANY) && loopback.sin_port != 0) {
            loopback.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            return real_bind(fd, (const struct sockaddr *)&loopback, sizeof(loopback));
        }
    }
    return real_bind(fd, address, length);
}
