#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <nftables/libnftables.h>
#include <sched.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

/* Haskell code must never run in another network namespace. GHC's runtime
 * starts OS threads from any of its threads, and they inherit the namespace.
 * Later they run any other code of the process. Each call here therefore
 * returns to the thread's own namespace before it ends. */
static int enter(const char *path) {
    int home = open("/proc/thread-self/ns/net", O_RDONLY | O_CLOEXEC);
    if (home < 0)
        return -1;
    int target = open(path, O_RDONLY | O_CLOEXEC);
    int result = target < 0 ? -1 : setns(target, CLONE_NEWNET);
    int error = errno;
    if (target >= 0)
        close(target);
    if (result < 0) {
        close(home);
        errno = error;
        return -1;
    }
    return home;
}

static void leave(int home) {
    int error = errno;
    if (setns(home, CLONE_NEWNET) < 0)
        abort();
    close(home);
    errno = error;
}

/* The socket stays in the namespace that it was opened in. GHC's I/O
 * manager needs it non-blocking. */
int idr_socket_in(const char *namespace, int domain, int type, int protocol) {
    int home = enter(namespace);
    if (home < 0)
        return -1;
    int fd = socket(domain, type | SOCK_CLOEXEC | SOCK_NONBLOCK, protocol);
    leave(home);
    return fd;
}

struct nft_ctx *idr_nft_new(const char *namespace) {
    int home = enter(namespace);
    if (home < 0)
        return NULL;
    struct nft_ctx *context = nft_ctx_new(NFT_CTX_DEFAULT);
    leave(home);
    return context;
}

/* The status of the command, or -2 if the namespace cannot be entered. */
int idr_nft_run(const char *namespace, struct nft_ctx *context, const char *command) {
    int home = enter(namespace);
    if (home < 0)
        return -2;
    int status = nft_run_cmd_from_buffer(context, command);
    leave(home);
    return status;
}
