#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/openat2.h>
#include <sched.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

/* The mount API uses flags and size-tagged structures from Linux headers. */
int peer_pidfd(int sock) {
    int fd;
    socklen_t length = sizeof(fd);
    if (getsockopt(sock, SOL_SOCKET, SO_PEERPIDFD, &fd, &length) < 0)
        return -1;
    return fd;
}

int private_namespace(void) {
    if (unshare(CLONE_NEWNS) < 0)
        return -1;
    return mount(NULL, "/", NULL, MS_SLAVE | MS_REC, NULL);
}

int enter_namespace(int fd) {
    /* The RTS timer thread also inherits the filesystem context. */
    if (unshare(CLONE_FS) < 0)
        return -1;
    return setns(fd, CLONE_NEWNS);
}

int bind_path(const char *source, const char *target) {
    return mount(source, target, NULL, MS_BIND, NULL);
}

int isolate(const char *path) {
    return mount(NULL, path, NULL, MS_PRIVATE, NULL);
}

int anchor(const char *path, int receive) {
    /* Mount table readers may find the lower mount first after a swap.
     * Match the view's direction on both layers. A shared anchor would
     * turn an incoming slave tree into a shared peer on attachment. */
    if (receive)
        return mount(NULL, path, NULL, MS_SLAVE, NULL);
    if (isolate(path) < 0)
        return -1;
    return mount(NULL, path, NULL, MS_SHARED, NULL);
}

int share_tree(const char *source, const char *path) {
    if (mount(source, path, NULL, MS_REC | MS_BIND, NULL) < 0)
        return -1;
    return mount(NULL, path, NULL, MS_REC | MS_SHARED, NULL);
}

int directory_fd(const char *path) {
    struct open_how how = {
        .flags = O_DIRECTORY | O_CLOEXEC | O_PATH,
        .resolve = RESOLVE_NO_SYMLINKS
    };
    return syscall(SYS_openat2, AT_FDCWD, path, &how, sizeof(how));
}

int clone_tree(int source) {
    return open_tree(source, "", OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC |
                     AT_EMPTY_PATH | AT_RECURSIVE);
}

int receive_only(int tree) {
    struct mount_attr attr = { .propagation = MS_SLAVE };
    return mount_setattr(tree, "", AT_EMPTY_PATH | AT_RECURSIVE, &attr, sizeof(attr));
}

int put_tree(int tree, int target, int beneath) {
    return move_mount(tree, "", target, "", MOVE_MOUNT_F_EMPTY_PATH |
                      MOVE_MOUNT_T_EMPTY_PATH | (beneath ? MOVE_MOUNT_BENEATH : 0));
}

int unmount_path(const char *target) {
    return umount2(target, UMOUNT_NOFOLLOW);
}
