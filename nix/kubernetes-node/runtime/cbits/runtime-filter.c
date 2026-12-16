/* Export an additional native-ABI filter for setpriv to install after the
 * launcher has entered the worker namespaces and assumed the worker UID. */
#include <errno.h>
#include <linux/sched.h>
#include <seccomp.h>
#include <unistd.h>

int main(void) {
    scmp_filter_ctx filter = seccomp_init(SCMP_ACT_ALLOW);
    if (!filter)
        return 1;
    const int setup[] = {
        SCMP_SYS(setns), SCMP_SYS(unshare), SCMP_SYS(chroot),
        SCMP_SYS(setuid), SCMP_SYS(setgid), SCMP_SYS(setgroups),
        SCMP_SYS(setreuid), SCMP_SYS(setregid), SCMP_SYS(setresuid),
        SCMP_SYS(setresgid), SCMP_SYS(setfsuid), SCMP_SYS(setfsgid),
    };
    for (size_t i = 0; i < sizeof(setup) / sizeof(*setup); ++i)
        if (seccomp_rule_add(filter, SCMP_ACT_ERRNO(EPERM), setup[i], 0))
            return 1;

    /* Ordinary forks and threads still need clone. clone3 takes a pointer
     * to the flags, so let libc fall back to clone as systemd does. */
    if (seccomp_rule_add(filter, SCMP_ACT_ERRNO(ENOSYS), SCMP_SYS(clone3), 0))
        return 1;
    const unsigned flags[] = {
        CLONE_NEWUSER, CLONE_NEWPID, CLONE_NEWNS, CLONE_NEWIPC,
        CLONE_NEWUTS, CLONE_NEWNET, CLONE_NEWCGROUP,
    };
    for (size_t i = 0; i < sizeof(flags) / sizeof(*flags); ++i)
        if (seccomp_rule_add(filter, SCMP_ACT_ERRNO(EPERM), SCMP_SYS(clone), 1,
                             SCMP_A0(SCMP_CMP_MASKED_EQ, flags[i], flags[i])))
            return 1;
    return seccomp_export_bpf(filter, STDOUT_FILENO) != 0;
}
