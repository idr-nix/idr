#define _GNU_SOURCE
#include <dirent.h>
#include <endian.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <linux/capability.h>
#include <linux/close_range.h>
#include <linux/xattr.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/fsuid.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <unistd.h>

/* Joining or creating a user namespace requires a single-threaded process.
 * The threaded runtime cannot do that, so these functions fork. Until it
 * execs or exits, a forked child only uses async-signal-safe calls. */

static int write_all(int fd, const void *data, size_t length) {
    const char *p = data;
    while (length > 0) {
        ssize_t n = write(fd, p, length);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        p += n;
        length -= (size_t)n;
    }
    return 0;
}

static int read_full(int fd, void *data, size_t length) {
    char *p = data;
    while (length > 0) {
        ssize_t n = read(fd, p, length);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return -1;
        p += n;
        length -= (size_t)n;
    }
    return 0;
}

static int write_file(const char *path, const char *text) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;
    int result = write_all(fd, text, strlen(text));
    int saved = errno;
    close(fd);
    errno = saved;
    return result;
}

/* Reports {step, errno} to the parent and exits. */
static void fail_child(int report, int step) {
    int code[2] = {step, errno};
    write_all(report, code, sizeof(code));
    _exit(127);
}

static int reap(pid_t pid) {
    int status = 0;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR)
            return -1;
    return status;
}

/* Reads a child's report: 0 and a value on success, or the failing step
 * and errno. Returns the value or -1 with errno set and *step filled. */
static int collect(int fd, pid_t pid, int *step) {
    int code[2] = {-1, ECHILD};
    int got = read_full(fd, code, sizeof(code));
    close(fd);
    int status = reap(pid);
    if (got == 0 && code[0] == 0)
        return code[1];
    if (got < 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0) {
        *step = 0;
        return 0;
    }
    *step = got < 0 ? -1 : code[0];
    errno = got < 0 ? ECHILD : code[1];
    return -1;
}

/* Returns a descriptor of a new user namespace with the given maps, owned
 * by the caller's effective UID, or -1 with errno set. */
int idr_new_userns(const char *uid_map, const char *gid_map) {
    int ready[2], release[2];
    if (pipe2(ready, O_CLOEXEC) < 0)
        return -1;
    if (pipe2(release, O_CLOEXEC) < 0) {
        int saved = errno;
        close(ready[0]);
        close(ready[1]);
        errno = saved;
        return -1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        int saved = errno;
        close(ready[0]);
        close(ready[1]);
        close(release[0]);
        close(release[1]);
        errno = saved;
        return -1;
    }
    if (pid == 0) {
        char byte;
        int error = 0;
        close(ready[0]);
        close(release[1]);
        if (unshare(CLONE_NEWUSER) < 0)
            error = errno;
        if (write_all(ready[1], &error, sizeof(error)) < 0 || error != 0)
            _exit(1);
        /* Live until the parent has written the maps and opened the namespace. */
        while (read(release[0], &byte, 1) < 0 && errno == EINTR)
            ;
        _exit(0);
    }
    close(ready[1]);
    close(release[0]);
    int result = -1, saved = ECHILD;
    char path[64];
    if (read_full(ready[0], &saved, sizeof(saved)) < 0 || saved != 0)
        goto done;
    snprintf(path, sizeof(path), "/proc/%d/uid_map", (int)pid);
    if (write_file(path, uid_map) < 0) {
        saved = errno;
        goto done;
    }
    snprintf(path, sizeof(path), "/proc/%d/gid_map", (int)pid);
    if (write_file(path, gid_map) < 0) {
        saved = errno;
        goto done;
    }
    snprintf(path, sizeof(path), "/proc/%d/ns/user", (int)pid);
    result = open(path, O_RDONLY | O_CLOEXEC);
    if (result < 0)
        saved = errno;
done:
    close(ready[0]);
    close(release[1]);
    reap(pid);
    errno = saved;
    return result;
}

/* The calling unit can have a mount namespace of its own, which hides its
 * mounts from the machine. Other host services open the pins, so add and
 * remove them in the namespace of the machine. source NULL unmounts. */
static int in_machine(const char *source, const char *target, int flags) {
    pid_t pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        int machine = open("/proc/1/ns/mnt", O_RDONLY | O_CLOEXEC);
        if (machine < 0 || unshare(CLONE_FS) < 0 || setns(machine, CLONE_NEWNS) < 0)
            _exit(errno);
        int result = source ? mount(source, target, NULL, MS_BIND, NULL) : umount2(target, flags);
        _exit(result < 0 ? errno : 0);
    }
    int status = reap(pid);
    if (status < 0 || !WIFEXITED(status))
        errno = EIO;
    else if (WEXITSTATUS(status) == 0)
        return 0;
    else
        errno = WEXITSTATUS(status);
    return -1;
}

int idr_pin(int fd, const char *target) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/self/fd/%d", fd);
    return in_machine(path, target, 0);
}

int idr_unmount(const char *target, int detach) {
    return in_machine(NULL, target, UMOUNT_NOFOLLOW | (detach ? MNT_DETACH : 0));
}

/* A detached copy of the single mount at a path, without its submounts. */
int idr_clone_tree(const char *path) {
    return open_tree(AT_FDCWD, path, OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC);
}

/* Applies an ID mapping and the read-only flag to a detached mount. */
int idr_idmap_tree(int tree, int userns, int readonly) {
    struct mount_attr attr = {
        .attr_set = MOUNT_ATTR_IDMAP | MOUNT_ATTR_NOSUID | MOUNT_ATTR_NODEV |
                    (readonly ? MOUNT_ATTR_RDONLY : 0),
        .userns_fd = (uint64_t)userns,
    };
    return mount_setattr(tree, "", AT_EMPTY_PATH, &attr, sizeof(attr));
}

/* Creates a missing mount target at an absolute path with its parents, as an
 * empty file unless directory is set. Runs in a forked child. */
static int make_target(const char *path, int directory) {
    char buffer[4096];
    size_t length = strlen(path);
    if (length == 0 || length >= sizeof(buffer) || path[0] != '/') {
        errno = EINVAL;
        return -1;
    }
    memcpy(buffer, path, length + 1);
    for (size_t i = 1; i <= length; i++) {
        if (buffer[i] != '/' && buffer[i] != '\0')
            continue;
        char saved = buffer[i];
        buffer[i] = '\0';
        int file = saved == '\0' && !directory;
        if ((file ? mknod(buffer, S_IFREG | 0644, 0) : mkdir(buffer, 0755)) < 0 && errno != EEXIST)
            return -1;
        buffer[i] = saved;
    }
    return 0;
}

/* Uses a worker root's host ID for file access, keeping the capability to
 * mount. Host root cannot create files on the worker's own file systems,
 * whose user namespace does not map it, and would follow the worker's links
 * into the host's directories. */
static int access_as(uint32_t owner) {
    setfsgid(owner);
    setfsuid(owner);
    if ((uint32_t)setfsgid(-1) == owner && (uint32_t)setfsuid(-1) == owner)
        return 0;
    errno = EPERM;
    return -1;
}

/* Attaches detached mounts inside the mount namespace of a descriptor,
 * creating missing targets as owner. Returns 0, or -1 with errno set and
 * *failed set to the index of the failing tree (-1 for the namespace). */
int idr_attach_in(int mntns, uint32_t owner, int count, const int *trees, char *const *targets, int *failed) {
    int report[2];
    *failed = -1;
    if (pipe2(report, O_CLOEXEC) < 0)
        return -1;
    pid_t pid = fork();
    if (pid < 0) {
        int saved = errno;
        close(report[0]);
        close(report[1]);
        errno = saved;
        return -1;
    }
    if (pid == 0) {
        close(report[0]);
        if (unshare(CLONE_FS) < 0 || setns(mntns, CLONE_NEWNS) < 0 || access_as(owner) < 0)
            fail_child(report[1], -1);
        for (int i = 0; i < count; i++) {
            struct stat st;
            if (fstat(trees[i], &st) < 0 || make_target(targets[i], S_ISDIR(st.st_mode)) < 0 || move_mount(trees[i], "", AT_FDCWD, targets[i], MOVE_MOUNT_F_EMPTY_PATH) < 0)
                fail_child(report[1], i + 1);
        }
        _exit(0);
    }
    close(report[1]);
    int step = 0;
    int result = collect(report[0], pid, &step);
    if (result < 0)
        *failed = step > 0 ? step - 1 : -1;
    return result < 0 ? -1 : 0;
}

/* Unmounts paths inside the mount namespace of a descriptor and removes
 * the emptied directories as owner, ignoring paths that are already gone. */
int idr_detach_in(int mntns, uint32_t owner, int count, char *const *targets) {
    pid_t pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        if (unshare(CLONE_FS) < 0 || setns(mntns, CLONE_NEWNS) < 0 || access_as(owner) < 0)
            _exit(1);
        int bad = 0;
        for (int i = 0; i < count; i++) {
            if (umount2(targets[i], UMOUNT_NOFOLLOW | MNT_DETACH) < 0 && errno != EINVAL && errno != ENOENT)
                bad = 1;
            else if (rmdir(targets[i]) < 0 && errno != ENOENT && errno != ENOTEMPTY && errno != EBUSY)
                bad = 1;
        }
        _exit(bad);
    }
    int status = reap(pid);
    if (status >= 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0)
        return 0;
    errno = EIO;
    return -1;
}

/* Attaches each tree at its target inside the mount namespace of a
 * descriptor, unless the target already is the given file. A host that
 * replaces a file by rename detaches what other mount namespaces had mounted
 * on it, and a host mount that propagates there covers it. Returns the number
 * of trees attached, or -1 with errno set and *failed set to the index of
 * the failing target (-1 for the namespace). */
int idr_bind_in(int mntns, int count, const int *trees, const uint64_t *devices,
                 const uint64_t *inodes, char *const *targets, int *failed) {
    int report[2];
    *failed = -1;
    if (pipe2(report, O_CLOEXEC) < 0)
        return -1;
    pid_t pid = fork();
    if (pid < 0) {
        int saved = errno;
        close(report[0]);
        close(report[1]);
        errno = saved;
        return -1;
    }
    if (pid == 0) {
        int code[2] = {0, 0};
        close(report[0]);
        if (unshare(CLONE_FS) < 0 || setns(mntns, CLONE_NEWNS) < 0)
            fail_child(report[1], -1);
        for (int i = 0; i < count; i++) {
            struct stat st;
            for (int attempt = 0;; attempt++) {
                if (stat(targets[i], &st) < 0)
                    fail_child(report[1], i + 1);
                if (st.st_dev == devices[i] && st.st_ino == inodes[i])
                    break;
                if (attempt > 0) {
                    errno = ESTALE;
                    fail_child(report[1], i + 1);
                }
                code[1]++;
                if (move_mount(trees[i], "", AT_FDCWD, targets[i], MOVE_MOUNT_F_EMPTY_PATH) < 0)
                    fail_child(report[1], i + 1);
            }
        }
        write_all(report[1], code, sizeof(code));
        _exit(0);
    }
    close(report[1]);
    int step = 0;
    int result = collect(report[0], pid, &step);
    if (result < 0)
        *failed = step > 0 ? step - 1 : -1;
    return result;
}

/* Opens a directory that host root prepares for the worker and creates it if
 * missing. Links are followed only where their directory belongs to host
 * root alone. A directory created in the worker's tree gets its parent's
 * owner, so the worker can use it. */
int idr_open_owned(const char *path) {
    char buffer[4096];
    size_t length = strlen(path);
    if (length == 0 || length >= sizeof(buffer) || path[0] != '/') {
        errno = EINVAL;
        return -1;
    }
    memcpy(buffer, path, length + 1);
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    char *rest = buffer, *name;
    while (fd >= 0 && (name = strsep(&rest, "/")) != NULL) {
        struct stat parent;
        int next = -1, saved;
        if (*name == '\0')
            continue;
        if (fstat(fd, &parent) < 0)
            goto step;
        int trusted = parent.st_uid == 0 && (parent.st_mode & 022) == 0;
        if (mkdirat(fd, name, 0755) == 0) {
            if (parent.st_uid != 0 && fchownat(fd, name, parent.st_uid, parent.st_gid, AT_SYMLINK_NOFOLLOW) < 0)
                goto step;
        } else if (errno != EEXIST)
            goto step;
        next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (next < 0 && (errno == ELOOP || errno == ENOTDIR) && trusted)
            next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    step:
        saved = errno;
        close(fd);
        errno = saved;
        fd = next;
    }
    return fd;
}

struct shift {
    dev_t device;
    uint32_t from, to;
};

static uint32_t shifted(const struct shift *s, uint32_t id) {
    return id - s->from < 65536 ? id - s->from + s->to : id;
}

/* Overlayfs reads its opaque marker from user.* in a user namespace and from
 * trusted.* outside. Image layers carry the one of the mode that unpacked
 * them, so give a directory both. */
static int share_opaque(const char *path) {
    static const char *const names[] = {"trusted.overlay.opaque", "user.overlay.opaque"};
    char value[16];
    for (int i = 0; i < 2; i++) {
        ssize_t n = getxattr(path, names[i], value, sizeof(value));
        if (n > 0 && setxattr(path, names[1 - i], value, (size_t)n, 0) < 0)
            return -1;
        if (n < 0 && errno != ENODATA && errno != ENOTSUP)
            return -1;
    }
    return 0;
}

/* Changes the owner of the inode behind an O_PATH descriptor. chown clears
 * the set-ID bits and the capabilities of a file. The capabilities also name
 * the root of the user namespace that they hold in. */
static int shift_inode(const struct shift *s, int fd, const struct stat *st) {
    char path[64];
    struct vfs_ns_cap_data caps;
    ssize_t size = -1;
    uint32_t uid = shifted(s, st->st_uid), gid = shifted(s, st->st_gid);
    snprintf(path, sizeof(path), "/proc/self/fd/%d", fd);
    if (S_ISDIR(st->st_mode) && share_opaque(path) < 0)
        return -1;
    if (uid == st->st_uid && gid == st->st_gid)
        return 0;
    if (S_ISREG(st->st_mode)) {
        size = getxattr(path, XATTR_NAME_CAPS, &caps, sizeof(caps));
        if (size < 0 && errno != ENODATA && errno != ENOTSUP)
            return -1;
    }
    if (fchownat(fd, "", uid, gid, AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW) < 0)
        return -1;
    if (S_ISREG(st->st_mode) && (st->st_mode & 06000) != 0 && chmod(path, st->st_mode & 07777) < 0)
        return -1;
    if (size < (ssize_t)XATTR_CAPS_SZ_2)
        return 0;
    uint32_t root = shifted(s, size == (ssize_t)XATTR_CAPS_SZ_3 ? le32toh(caps.rootid) : 0);
    uint32_t flags = le32toh(caps.magic_etc) & ~VFS_CAP_REVISION_MASK;
    caps.magic_etc = htole32(flags | (root == 0 ? VFS_CAP_REVISION_2 : VFS_CAP_REVISION_3));
    caps.rootid = htole32(root);
    return setxattr(path, XATTR_NAME_CAPS, &caps, root == 0 ? XATTR_CAPS_SZ_2 : XATTR_CAPS_SZ_3, 0);
}

static int shift_children(const struct shift *s, int directory) {
    int own = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    DIR *stream = own < 0 ? NULL : fdopendir(own);
    if (stream == NULL) {
        if (own >= 0)
            close(own);
        return -1;
    }
    int result = 0;
    struct dirent *entry;
    while (result == 0 && (errno = 0, entry = readdir(stream)) != NULL) {
        struct stat st;
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0)
            continue;
        int fd = openat(directory, entry->d_name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0 || fstat(fd, &st) < 0)
            result = -1;
        else if (st.st_dev == s->device && ((S_ISDIR(st.st_mode) && shift_children(s, fd) < 0) || shift_inode(s, fd, &st) < 0))
            result = -1;
        int saved = errno;
        if (fd >= 0)
            close(fd);
        errno = saved;
    }
    int saved = errno;
    closedir(stream);
    errno = saved;
    return result < 0 || saved != 0 ? -1 : 0;
}

/* Moves the 65,536 IDs at from to to, for everything below a directory on
 * its file system. The directory itself comes last and is left to the
 * caller: its owner tells whether a tree is complete. */
int idr_shift_below(int directory, uint32_t from, uint32_t to) {
    struct stat st;
    if (fstat(directory, &st) < 0)
        return -1;
    struct shift s = {.device = st.st_dev, .from = from, .to = to};
    return shift_children(&s, directory);
}

/* Takes over the open directory own. Removing entries while reading a
 * directory may skip some, so it is read again until a pass finds nothing
 * to remove. */
static int empty_children(int own, uint64_t mount, int top) {
    DIR *stream = fdopendir(own);
    if (stream == NULL) {
        int saved = errno;
        close(own);
        errno = saved;
        return -1;
    }
    int directory = dirfd(stream), result = 0, removed;
    do {
        struct dirent *entry;
        removed = 0;
        rewinddir(stream);
        while (result == 0 && (errno = 0, entry = readdir(stream)) != NULL) {
            const char *name = entry->d_name;
            struct statx st;
            if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0 || (top && strcmp(name, "lost+found") == 0))
                continue;
            if (statx(directory, name, AT_SYMLINK_NOFOLLOW | AT_NO_AUTOMOUNT, STATX_TYPE | STATX_MNT_ID, &st) < 0)
                result = -1;
            else if (!S_ISDIR(st.stx_mode))
                result = unlinkat(directory, name, 0);
            else if (!(st.stx_mask & STATX_MNT_ID) || st.stx_mnt_id != mount) {
                errno = EBUSY;
                result = -1;
            } else {
                int child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                if (child < 0 || empty_children(child, mount, 0) < 0 || unlinkat(directory, name, AT_REMOVEDIR) < 0)
                    result = -1;
            }
            removed++;
        }
        if (result == 0 && errno != 0)
            result = -1;
    } while (result == 0 && removed > 0);
    int saved = errno;
    closedir(stream);
    errno = saved;
    return result;
}

/* Removes everything below a directory but the lost+found of a file system
 * mounted there, without following links. Another mount below it fails
 * with EBUSY, before anything on it is removed. */
int idr_empty_below(int directory) {
    struct statx st;
    if (statx(directory, "", AT_EMPTY_PATH, STATX_MNT_ID, &st) < 0)
        return -1;
    if (!(st.stx_mask & STATX_MNT_ID)) {
        errno = ENOSYS;
        return -1;
    }
    int own = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    return own < 0 ? -1 : empty_children(own, st.stx_mnt_id, 1);
}

/* Mounts sysfs for the caller's network namespace and attaches it read-only
 * at /sys in the mount namespace mntns, with the caller's cgroup2 mount at
 * /sys/fs/cgroup. Worker root cannot mount sysfs itself while the host owns
 * the network namespace. */
int idr_attach_sysfs(int mntns, int *failed) {
    int report[2];
    *failed = -1;
    if (pipe2(report, O_CLOEXEC) < 0)
        return -1;
    pid_t pid = fork();
    if (pid < 0) {
        int saved = errno;
        close(report[0]);
        close(report[1]);
        errno = saved;
        return -1;
    }
    if (pid == 0) {
        close(report[0]);
        if (unshare(CLONE_FS) < 0)
            fail_child(report[1], 1);
        int cgroup = open_tree(AT_FDCWD, "/sys/fs/cgroup", OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC);
        if (cgroup < 0)
            fail_child(report[1], 2);
        int fs = fsopen("sysfs", FSOPEN_CLOEXEC);
        if (fs < 0)
            fail_child(report[1], 4);
        if (fsconfig(fs, FSCONFIG_CMD_CREATE, NULL, NULL, 0) < 0)
            fail_child(report[1], 5);
        int sys = fsmount(fs, FSMOUNT_CLOEXEC, MOUNT_ATTR_RDONLY | MOUNT_ATTR_NOSUID | MOUNT_ATTR_NODEV | MOUNT_ATTR_NOEXEC);
        if (sys < 0)
            fail_child(report[1], 6);
        if (setns(mntns, CLONE_NEWNS) < 0)
            fail_child(report[1], 7);
        if (move_mount(sys, "", AT_FDCWD, "/sys", MOVE_MOUNT_F_EMPTY_PATH) < 0)
            fail_child(report[1], 8);
        if (move_mount(cgroup, "", AT_FDCWD, "/sys/fs/cgroup", MOVE_MOUNT_F_EMPTY_PATH) < 0)
            fail_child(report[1], 9);
        _exit(0);
    }
    close(report[1]);
    int step = 0;
    int result = collect(report[0], pid, &step);
    if (result < 0)
        *failed = step;
    return result < 0 ? -1 : 0;
}

/* Namespaces to join, the user namespace first. A descriptor of -1 is
 * skipped. */
struct idr_join {
    int user, mnt, ipc, uts, pid;
};

static int join(const struct idr_join *ns) {
    if (ns->user >= 0 && setns(ns->user, CLONE_NEWUSER) < 0)
        return 2;
    if (ns->mnt >= 0 && setns(ns->mnt, CLONE_NEWNS) < 0)
        return 3;
    if (ns->ipc >= 0 && setns(ns->ipc, CLONE_NEWIPC) < 0)
        return 4;
    if (ns->uts >= 0 && setns(ns->uts, CLONE_NEWUTS) < 0)
        return 5;
    if (ns->pid >= 0 && setns(ns->pid, CLONE_NEWPID) < 0)
        return 6;
    return 0;
}

static void reset_signals(void) {
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    for (int sig = 1; sig < NSIG; sig++)
        if (sig != SIGKILL && sig != SIGSTOP)
            signal(sig, SIG_DFL);
}

/* Inside the joined user namespace: become its root. Supplementary host
 * groups set before joining stay in effect unless clear is set. */
static void become_root(int report, int clear) {
    if (clear && setgroups(0, NULL) < 0)
        fail_child(report, 20);
    if (setresgid(0, 0, 0) < 0)
        fail_child(report, 21);
    if (setresuid(0, 0, 0) < 0)
        fail_child(report, 22);
}

/* Joining a user namespace leaves the process attachable for that namespace's
 * root, while it still has host UID 0. An exec makes it dumpable again. */
static void hide_from_worker(int report) {
    if (prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) < 0)
        fail_child(report, 16);
}

/* Starts a program as root of existing namespaces. The caller must be a
 * child subreaper: the intermediate child exits after the fork for the PID
 * namespace and the program is reparented to the caller, which can then
 * wait for it. Host supplementary groups are set before joining (ngroups
 * < 0 keeps the caller's). With cgroup, the cgroup.procs file of another
 * cgroup than the caller's, the program starts there. Reports {0, pid} or
 * {step, errno} on report and returns the intermediate child's PID or -1. */
pid_t idr_spawn_in(const struct idr_join *ns, const gid_t *groups, int ngroups, int cgroup, int report,
                   int proceed, int release,
                   const char *path, char *const argv[], char *const envp[]) {
    pid_t pid = fork();
    if (pid != 0)
        return pid;
    close(release);
    if (cgroup >= 0 && write_all(cgroup, "0", 1) < 0)
        fail_child(report, 17);
    if (ngroups >= 0 && setgroups((size_t)ngroups, groups) < 0)
        fail_child(report, 10);
    if (unshare(CLONE_FS) < 0)
        fail_child(report, 11);
    hide_from_worker(report);
    int step = join(ns);
    if (step != 0)
        fail_child(report, step);
    if (chdir("/") < 0)
        fail_child(report, 12);
    pid_t program = fork();
    if (program < 0)
        fail_child(report, 13);
    if (program > 0) {
        int code[2] = {0, program};
        write_all(report, code, sizeof(code));
        _exit(0);
    }
    /* A daemon outside the starting unit must have a cleanup record before
     * it can run. EOF means the start command died without releasing it. */
    char go;
    if (read_full(proceed, &go, 1) < 0 || go != '1')
        _exit(1);
    become_root(report, 0);
    reset_signals();
    syscall(SYS_close_range, 3, ~0U, CLOSE_RANGE_CLOEXEC);
    execve(path, argv, envp);
    fail_child(report, 14);
    return -1;
}

/* Creates the worker's mount, IPC, UTS and PID namespaces inside a user
 * namespace and execs the init of the PID namespace there as its root with
 * descriptor keep inherited. Reports like idr_spawn_in. */
pid_t idr_spawn_init(int userns, const char *hostname, int report, int keep,
                     const char *path, char *const argv[], char *const envp[]) {
    pid_t pid = fork();
    if (pid != 0)
        return pid;
    if (unshare(CLONE_FS) < 0)
        fail_child(report, 11);
    hide_from_worker(report);
    if (setns(userns, CLONE_NEWUSER) < 0)
        fail_child(report, 2);
    if (unshare(CLONE_NEWNS | CLONE_NEWIPC | CLONE_NEWUTS | CLONE_NEWPID) < 0)
        fail_child(report, 7);
    /* A mount namespace owned by a less privileged user namespace already
     * receives host mounts only. Make that explicit for every mount. */
    if (mount(NULL, "/", NULL, MS_REC | MS_SLAVE, NULL) < 0)
        fail_child(report, 8);
    if (sethostname(hostname, strlen(hostname)) < 0)
        fail_child(report, 9);
    if (chdir("/") < 0)
        fail_child(report, 12);
    pid_t init = fork();
    if (init < 0)
        fail_child(report, 13);
    if (init > 0) {
        int code[2] = {0, init};
        write_all(report, code, sizeof(code));
        _exit(0);
    }
    become_root(report, 1);
    reset_signals();
    syscall(SYS_close_range, 3, ~0U, CLOSE_RANGE_CLOEXEC);
    if (keep >= 0 && fcntl(keep, F_SETFD, 0) < 0)
        fail_child(report, 15);
    execve(path, argv, envp);
    fail_child(report, 14);
    return -1;
}

int idr_subreaper(void) { return prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0); }

/* Worker-side mount operations of the init, which runs in its own image. */
int idr_mount(const char *source, const char *target, const char *type, unsigned long flags, const char *data) {
    return mount(source, target, type, flags, data);
}

/* A copied mount receives mount events from its origin but sends none. */
int idr_receive_only(int tree) {
    struct mount_attr attr = {.propagation = MS_SLAVE};
    return mount_setattr(tree, "", AT_EMPTY_PATH | AT_RECURSIVE, &attr, sizeof(attr));
}

/* A detached copy of the mount at a path with all its submounts. */
int idr_clone_recursive(const char *path) {
    return open_tree(AT_FDCWD, path, OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC | AT_RECURSIVE);
}

int idr_readonly_tree(int tree) {
    struct mount_attr attr = {.attr_set = MOUNT_ATTR_RDONLY};
    return mount_setattr(tree, "", AT_EMPTY_PATH | AT_RECURSIVE, &attr, sizeof(attr));
}

/* A descriptor that becomes readable when the process exits. */
int idr_pidfd(pid_t pid) { return (int)syscall(SYS_pidfd_open, pid, 0); }

int idr_signal_pidfd(int fd, int sig) {
    int r = syscall(SYS_pidfd_send_signal, fd, sig, NULL, 0);
    return r < 0 && errno == ESRCH ? 0 : r;
}

int idr_passcred(int fd) {
    return setsockopt(fd, SOL_SOCKET, SO_PASSCRED, &(int){1}, sizeof(int));
}

/* All daemons in the worker have the same UID. Accept only the one
 * being started. Its PID cannot be reused while it is our unreaped child. */
ssize_t idr_notification(int sock, int pidfd, pid_t child, char *data, size_t size) {
    struct pollfd fds[] = {{sock, POLLIN, 0}, {pidfd, POLLIN, 0}};
    for (;;) {
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (fds[1].revents)
            return 0;
        union {
            char bytes[CMSG_SPACE(sizeof(struct ucred))];
            struct cmsghdr align;
        } control;
        struct iovec part = {.iov_base = data, .iov_len = size};
        struct msghdr msg = {.msg_iov = &part, .msg_iovlen = 1,
                             .msg_control = control.bytes, .msg_controllen = sizeof(control.bytes)};
        ssize_t n = recvmsg(sock, &msg, MSG_CMSG_CLOEXEC | MSG_DONTWAIT);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN)
                continue;
            return -1;
        }
        struct cmsghdr *h = CMSG_FIRSTHDR(&msg);
        if (!n || (msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC)) || !h ||
            h->cmsg_level != SOL_SOCKET || h->cmsg_type != SCM_CREDENTIALS ||
            h->cmsg_len != CMSG_LEN(sizeof(struct ucred)))
            continue;
        struct ucred sender;
        memcpy(&sender, CMSG_DATA(h), sizeof(sender));
        if (sender.pid == child)
            return n;
    }
}
