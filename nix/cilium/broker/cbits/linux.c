#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/magic.h>
#include <linux/nsfs.h>

#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/pidfd.h>
#include <sys/socket.h>
#include <sys/vfs.h>
#include <unistd.h>

#ifndef SO_NETNS_COOKIE
#define SO_NETNS_COOKIE 71
#endif
#ifndef SO_PEERPIDFD
#define SO_PEERPIDFD 77
#endif

/* Each message is one packet, which carries at most one descriptor. */
ssize_t idr_send(int sock, const void *data, size_t length, int fd) {
    union {
        char bytes[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } control;
    struct iovec part = {.iov_base = (void *)data, .iov_len = length};
    struct msghdr msg = {.msg_iov = &part, .msg_iovlen = 1};
    if (fd >= 0) {
        memset(&control, 0, sizeof(control));
        msg.msg_control = control.bytes;
        msg.msg_controllen = sizeof(control.bytes);
        struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
        header->cmsg_level = SOL_SOCKET;
        header->cmsg_type = SCM_RIGHTS;
        header->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(header), &fd, sizeof(fd));
    }
    return sendmsg(sock, &msg, MSG_NOSIGNAL | MSG_DONTWAIT);
}

ssize_t idr_receive(int sock, void *data, size_t length, int *fd) {
    union {
        char bytes[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } control;
    struct iovec part = {.iov_base = data, .iov_len = length};
    /* The padding of CMSG_SPACE would hold a second descriptor. */
    struct msghdr msg = {.msg_iov = &part,
                         .msg_iovlen = 1,
                         .msg_control = control.bytes,
                         .msg_controllen = CMSG_LEN(sizeof(int))};
    *fd = -1;
    ssize_t count = recvmsg(sock, &msg, MSG_CMSG_CLOEXEC | MSG_DONTWAIT);
    if (count < 0)
        return -1;
    for (struct cmsghdr *h = CMSG_FIRSTHDR(&msg); h; h = CMSG_NXTHDR(&msg, h))
        if (h->cmsg_level == SOL_SOCKET && h->cmsg_type == SCM_RIGHTS &&
            h->cmsg_len == CMSG_LEN(sizeof(int)))
            memcpy(fd, CMSG_DATA(h), sizeof(*fd));
    if (msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC)) {
        if (*fd >= 0)
            close(*fd);
        *fd = -1;
        errno = EMSGSIZE;
        return -1;
    }
    return count;
}

/* The pidfd names the process that connected, so a recycled PID cannot
 * answer for it. */
int idr_peer_user_namespace(int sock) {
    int peer;
    socklen_t length = sizeof(peer);
    if (getsockopt(sock, SOL_SOCKET, SO_PEERPIDFD, &peer, &length) < 0)
        return -1;
    int fd = ioctl(peer, PIDFD_GET_USER_NAMESPACE, 0);
    int saved = errno;
    close(peer);
    errno = saved;
    return fd;
}

/* The CLONE_NEW* flag of a namespace, or -1 for another file. The caller
 * chooses the file, and other files give the request a meaning of their own. */
int idr_namespace_type(int fd) {
    struct statfs fs;
    if (fstatfs(fd, &fs) < 0 || fs.f_type != NSFS_MAGIC)
        return -1;
    return ioctl(fd, NS_GET_NSTYPE);
}

int idr_namespace_owner(int fd) { return ioctl(fd, NS_GET_USERNS); }

int idr_namespace_parent(int fd) { return ioctl(fd, NS_GET_PARENT); }

/* Unlike its inode number, the cookie of a network namespace is never used
 * again before a reboot. */
int idr_network_cookie(int fd, uint64_t *cookie) {
    socklen_t length = sizeof(*cookie);
    int home = open("/proc/thread-self/ns/net", O_RDONLY | O_CLOEXEC);
    if (home < 0)
        return -1;
    int result = setns(fd, CLONE_NEWNET);
    if (result == 0) {
        int sock = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
        result = sock < 0 ? -1
                          : getsockopt(sock, SOL_SOCKET, SO_NETNS_COOKIE,
                                       cookie, &length);
        int saved = errno;
        if (sock >= 0)
            close(sock);
        /* The thread serves other requests afterwards. */
        if (setns(home, CLONE_NEWNET) < 0)
            abort();
        errno = saved;
    }
    int saved = errno;
    close(home);
    errno = saved;
    return result;
}

int idr_pin(int fd, const char *target) {
    char source[32];
    snprintf(source, sizeof(source), "/proc/self/fd/%d", fd);
    return mount(source, target, NULL, MS_BIND, NULL);
}

int idr_unpin(const char *target) { return umount2(target, MNT_DETACH); }
