/* The service's main process execs the actual application, preserving PID,
 * sockets, notify credentials and signals. The checker stays in the same
 * systemd sandbox and cgroup. It is not a child that the application has to
 * reap, and holds no application files or sockets.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/pidfd.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

/* A service may have a client socket on stdin, stdout or stderr. Only pass
 * the service's journal stream to probes. */
static int journal_stream(void)
{
    const char *stream = getenv("JOURNAL_STREAM");
    uintmax_t dev, ino;
    if (stream && sscanf(stream, "%" SCNuMAX ":%" SCNuMAX, &dev, &ino) == 2) {
        for (int fd = 2; fd >= 1; --fd) {
            struct stat s;
            if (fstat(fd, &s) == 0 && s.st_dev == dev && s.st_ino == ino)
                return fd;
        }
    }
    return -1;
}

/* Return the pipe end that the launcher's successful exec closes. The monitor
 * then knows the real program has started. Its other descriptor names that
 * exact process even if its PID is reused, and its descriptor 5 is the report. */
int idr_readiness_start(const char *self, const char *config, int report)
{
    int log = journal_stream();
    int parent = pidfd_open(getpid(), 0);
    if (parent < 0)
        return -1;
    int started[2];
    if (pipe2(started, O_CLOEXEC) < 0) {
        int err = errno;
        close(parent);
        errno = err;
        return -1;
    }
    pid_t child = fork();
    if (child == 0) {
        pid_t monitor = fork();
        if (monitor < 0)
            _exit(1);
        if (monitor != 0)
            _exit(0);
        /* Copy before replacing either destination: applications can start
         * with any subset of the low-numbered descriptors already open. */
        int life = fcntl(parent, F_DUPFD_CLOEXEC, 6);
        int gate = fcntl(started[0], F_DUPFD_CLOEXEC, 6);
        int written = fcntl(report, F_DUPFD_CLOEXEC, 6);
        if (life < 0 || gate < 0 || written < 0 || dup2(life, 3) < 0 ||
            dup2(gate, 4) < 0 || dup2(written, 5) < 0)
            _exit(1);
        int null = open("/dev/null", O_RDWR);
        if (null < 0 || dup2(log >= 0 ? log : null, 1) < 0 ||
            dup2(1, 2) < 0 || dup2(null, 0) < 0)
            _exit(1);
        closefrom(6);
        execl(self, self, "monitor", config, (char *)NULL);
        _exit(127);
    }
    int status = 0;
    pid_t waited = child;
    if (child > 0) {
        do {
            waited = waitpid(child, &status, 0);
        } while (waited < 0 && errno == EINTR);
    }
    int err = errno;
    close(parent);
    close(started[0]);
    if (waited < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        close(started[1]);
        errno = waited < 0 ? err : EAGAIN;
        return -1;
    }
    return started[1];
}
