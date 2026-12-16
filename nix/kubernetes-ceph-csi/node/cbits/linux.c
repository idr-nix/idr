#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/openat2.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

/* Each call that enters the worker's mount namespace returns to the
 * host's before it ends, on one OS thread. Paths there can name nothing
 * outside the worker's view. A thread that cannot return must not run on. */
static int enter(int namespace) {
    int host = open("/proc/thread-self/ns/mnt", O_RDONLY | O_CLOEXEC);
    if (host < 0)
        return -1;
    if (unshare(CLONE_FS) < 0 || setns(namespace, CLONE_NEWNS) < 0) {
        int error = errno;
        close(host);
        errno = error;
        return -1;
    }
    return host;
}

static int leave(int host, int result) {
    int error = errno;
    if (setns(host, CLONE_NEWNS) < 0)
        abort();
    close(host);
    errno = error;
    return result;
}

static int resolve(int directory, const char *path, int flags, int links) {
    struct open_how how = {
        .flags = flags | O_CLOEXEC,
        .resolve = RESOLVE_NO_MAGICLINKS | (links ? 0 : RESOLVE_NO_SYMLINKS)
    };
    return syscall(SYS_openat2, directory, path, &how, sizeof(how));
}

/* Opens a directory or, with an owner, a file. The worker chooses what is
 * at the path, so a file must be its own: root would also read files that
 * the worker can name but not read. */
int idr_open(int namespace, const char *path, long owner, int links) {
    int host = enter(namespace);
    if (host < 0)
        return -1;
    int fd = resolve(AT_FDCWD, path, owner < 0 ? O_PATH | O_DIRECTORY : O_RDONLY | O_NONBLOCK, links);
    struct stat info;
    if (fd >= 0 && owner >= 0 &&
        (fstat(fd, &info) < 0 || !S_ISREG(info.st_mode) || info.st_uid != (uid_t)owner)) {
        close(fd);
        fd = -1;
        errno = EPERM;
    }
    return leave(host, fd);
}

/* The worker's filesystems may only know the worker's IDs, so that host
 * root cannot own anything there. Raw calls change this thread alone. */
static void act_as(unsigned owner) {
    syscall(SYS_setfsgid, owner);
    syscall(SYS_setfsuid, owner);
}

static int act_as_root(int result) {
    int error = errno;
    syscall(SYS_setfsuid, 0);
    syscall(SYS_setfsgid, 0);
    if (syscall(SYS_setfsuid, -1) != 0)
        abort();
    errno = error;
    return result;
}

/* Creates one directory below an open one, for the given owner. */
int idr_directory(int parent, const char *name, unsigned owner) {
    act_as(owner);
    if (act_as_root(mkdirat(parent, name, 0750)) < 0 && errno != EEXIST)
        return -1;
    return openat(parent, name, O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
}

/* A socket that the given owner may connect to. It appears under its name
 * only once it accepts connections. */
int idr_listen(int parent, const char *name, unsigned owner) {
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    char hidden[64];
    int size = snprintf(hidden, sizeof(hidden), ".idr-%.40s", name);
    if (size < 0 || size >= (int)sizeof(hidden)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    snprintf(address.sun_path, sizeof(address.sun_path), "/proc/self/fd/%d/%s", parent, hidden);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0)
        return -1;
    act_as(owner);
    int result = unlinkat(parent, hidden, 0);
    if (result < 0 && errno == ENOENT)
        result = 0;
    if (result == 0)
        result = bind(fd, (struct sockaddr *)&address, sizeof(address));
    if (result == 0)
        result = listen(fd, 64);
    if (result == 0)
        result = renameat(parent, hidden, parent, name);
    if (act_as_root(result) < 0) {
        int error = errno;
        close(fd);
        errno = error;
        return -1;
    }
    return fd;
}

/* IDs of a mount are never reused before the next boot. */
int idr_mount_id(int fd, uint64_t *id) {
    struct statx info;
    if (statx(fd, "", AT_EMPTY_PATH, STATX_MNT_ID_UNIQUE, &info) < 0)
        return -1;
    if (!(info.stx_mask & STATX_MNT_ID_UNIQUE)) {
        errno = ENOTSUP;
        return -1;
    }
    *id = info.stx_mnt_id;
    return 0;
}

/* A clone of the host's mount with disk IDs mapped by a user namespace.
 * Device nodes on a volume must not open the host's devices. */
int idr_map(const char *source, int users, int readonly) {
    struct mount_attr attr = {
        .attr_set = MOUNT_ATTR_IDMAP | MOUNT_ATTR_NODEV |
                    (readonly ? MOUNT_ATTR_RDONLY : 0),
        .propagation = MS_PRIVATE,
        .userns_fd = users
    };
    int tree = open_tree(AT_FDCWD, source, OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC);
    if (tree < 0)
        return -1;
    if (mount_setattr(tree, "", AT_EMPTY_PATH, &attr, sizeof(attr)) < 0) {
        int error = errno;
        close(tree);
        errno = error;
        return -1;
    }
    return tree;
}

/* An empty, read-only filesystem that stands in for a volume. */
int idr_placeholder(void) {
    int fs = fsopen("tmpfs", FSOPEN_CLOEXEC);
    if (fs < 0)
        return -1;
    int tree = -1;
    if (fsconfig(fs, FSCONFIG_SET_STRING, "source", "idr-volume-pending", 0) == 0 &&
        fsconfig(fs, FSCONFIG_SET_STRING, "mode", "0555", 0) == 0 &&
        fsconfig(fs, FSCONFIG_SET_STRING, "size", "4096", 0) == 0 &&
        fsconfig(fs, FSCONFIG_CMD_CREATE, NULL, NULL, 0) == 0)
        tree = fsmount(fs, FSMOUNT_CLOEXEC,
                       MOUNT_ATTR_RDONLY | MOUNT_ATTR_NODEV | MOUNT_ATTR_NOEXEC | MOUNT_ATTR_NOSUID);
    int error = errno;
    close(fs);
    errno = error;
    return tree;
}

/* The kernel refuses to bind an unbindable mount, so that no container can
 * start with the placeholder. A shared parent only takes bindable trees.
 * The volume goes beneath the placeholder, which is removed afterwards: the
 * directory below must never show, as a container would write into it. */
int idr_attach(int namespace, int tree, int target, int unbindable, int beneath) {
    int host = enter(namespace);
    if (host < 0)
        return -1;
    int result = move_mount(tree, "", target, "", MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH |
                            (beneath ? MOVE_MOUNT_BENEATH : 0));
    if (result == 0 && unbindable) {
        struct mount_attr attr = { .propagation = MS_UNBINDABLE };
        result = mount_setattr(tree, "", AT_EMPTY_PATH, &attr, sizeof(attr));
    }
    return leave(host, result);
}

/* Removes the topmost mount at a path if it is the expected one. Returns
 * 1 if nothing is mounted there, or the path is gone. */
int idr_detach(int namespace, const char *path, const char *parent, uint64_t expected) {
    int host = enter(namespace);
    if (host < 0)
        return -1;
    int result = -1;
    uint64_t found, above;
    int target = resolve(AT_FDCWD, path, O_PATH, 0);
    int directory = target < 0 ? -1 : resolve(AT_FDCWD, parent, O_PATH | O_DIRECTORY, 0);
    if (target < 0)
        result = errno == ENOENT ? 1 : -1;
    else if (directory >= 0 && idr_mount_id(target, &found) == 0 &&
             idr_mount_id(directory, &above) == 0) {
        if (found == above)
            result = 1;
        else if (found != expected)
            errno = EEXIST;
        else {
            close(target);
            target = -1;
            result = umount2(path, UMOUNT_NOFOLLOW);
        }
    }
    int error = errno;
    if (target >= 0)
        close(target);
    if (directory >= 0)
        close(directory);
    errno = error;
    return leave(host, result);
}

static int put(pid_t pid, const char *name, const char *text) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/%s", pid, name);
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;
    ssize_t n = write(fd, text, strlen(text));
    int error = errno;
    close(fd);
    errno = error;
    return n == (ssize_t)strlen(text) ? 0 : -1;
}

/* A user namespace that only holds an ID map. Its process never runs code
 * of ours beyond waiting, and is gone when this returns. */
int idr_user_namespace(const char *uids, const char *gids) {
    pid_t pid = syscall(SYS_clone, CLONE_NEWUSER | SIGCHLD, 0, 0, 0, 0);
    if (pid < 0)
        return -1;
    if (pid == 0)
        for (;;)
            syscall(SYS_ppoll, NULL, 0, NULL, NULL, 0);
    int fd = -1;
    if (put(pid, "uid_map", uids) == 0 && put(pid, "gid_map", gids) == 0) {
        char path[64];
        snprintf(path, sizeof(path), "/proc/%d/ns/user", pid);
        fd = open(path, O_RDONLY | O_CLOEXEC);
    }
    int error = errno;
    kill(pid, SIGKILL);
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR)
        ;
    errno = error;
    return fd;
}

static int own(int fd, const struct stat *info, gid_t group) {
    if (info->st_gid != group &&
        fchownat(fd, "", -1, group, AT_EMPTY_PATH) < 0)
        return -1;
    if (S_ISLNK(info->st_mode))
        return 0;
    mode_t wanted = (info->st_mode & 07777) | 0660 | (S_ISDIR(info->st_mode) ? S_ISGID | 0110 : 0);
    /* A change of group clears the set-ID bits. */
    if (wanted == (info->st_mode & 07777) && info->st_gid == group)
        return 0;
    return syscall(SYS_fchmodat2, fd, "", wanted, AT_EMPTY_PATH);
}

/* A volume's writer chooses the depth, which costs stack and descriptors. No
 * deeper directory has a path that fits PATH_MAX. */
#define MAX_DEPTH 2048

/* Entries can change while other Pods write to the volume. Every step
 * stays on the opened entry and on the volume's filesystem. */
static int descend(int directory, const struct stat *info, gid_t group, int depth) {
    if (depth > MAX_DEPTH) {
        errno = ENAMETOOLONG;
        return -1;
    }
    int again = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    DIR *entries = again < 0 ? NULL : fdopendir(again);
    if (!entries) {
        int error = errno;
        if (again >= 0)
            close(again);
        errno = error;
        return -1;
    }
    int result = 0;
    while (result == 0) {
        errno = 0;
        struct dirent *entry = readdir(entries);
        if (!entry) {
            result = errno ? -1 : 0;
            break;
        }
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, ".."))
            continue;
        int fd = openat(directory, entry->d_name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
        struct stat child;
        if (fd < 0) {
            result = errno == ENOENT ? 0 : -1;
            continue;
        }
        if (fstat(fd, &child) < 0)
            result = -1;
        else if (child.st_dev == info->st_dev) {
            if (S_ISDIR(child.st_mode))
                result = descend(fd, &child, group, depth + 1);
            if (result == 0)
                result = own(fd, &child, group);
        }
        int error = errno;
        close(fd);
        errno = error;
    }
    int error = errno;
    closedir(entries);
    errno = error;
    return result;
}

/* Kubelet's fsGroup. The root comes last, so that an interrupted run is
 * repeated under the OnRootMismatch policy. */
int idr_group(const char *path, unsigned group, int mismatch) {
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0)
        return -1;
    struct stat info;
    int result = fstat(fd, &info);
    if (result == 0 &&
        !(mismatch && info.st_gid == group && (info.st_mode & 02770) == 02770)) {
        result = descend(fd, &info, group, 0);
        if (result == 0)
            result = own(fd, &info, group);
    }
    int error = errno;
    close(fd);
    errno = error;
    return result;
}
