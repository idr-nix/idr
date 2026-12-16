# A minimal worker: containerd as the root of a user namespace, in a network
# namespace that belongs to the host. It stands for nix/kubernetes-node.
import ctypes
import json
import os
import secrets
import signal
import subprocess
import sys
from pathlib import Path

name, base, count, view, config = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5]
home = Path("/run/worker") / name
cgroup = Path("/sys/fs/cgroup" + Path("/proc/self/cgroup").read_text().strip().removeprefix("0::"))


def mount(*args):
    subprocess.run(["mount", *args], check=True)


def inside():
    """PID 1 of the worker."""
    mount("--make-rslave", "/")
    mount("-t", "proc", "proc", "/proc")
    mount("-t", "cgroup2", "cgroup2", "/sys/fs/cgroup")
    system = os.path.realpath("/run/current-system")
    for path in ["/var", "/tmp"]:
        mount("-t", "tmpfs", "-o", "mode=0755", "tmpfs", path)
    # The socket of the host's agent must not be reachable either way.
    mount("-t", "tmpfs", "-o", "mode=0755", "tmpfs", "/run")
    Path("/run/cilium").mkdir()
    mount("--bind", "/srv/cilium", "/run/cilium")
    Path("/run/current-system").symlink_to(system)
    Path("/var/run").symlink_to("/run")
    for path in ["/var/lib", "/var/log/pods", "/run/netns", "/run/lock"]:
        Path(path).mkdir(parents=True)
    mount("--make-rshared", "/")
    libc = ctypes.CDLL(None)
    libc.sethostname(name.encode(), len(name))
    os.environ["PATH"] = system + "/sw/bin"
    child = None
    while True:
        if child is None:
            child = subprocess.Popen(["containerd", "--config", config]).pid
        gone, _ = os.wait()
        if gone == child:
            child = None


def leader():
    os.setresgid(0, 0, 0)
    os.setresuid(0, 0, 0)
    os.unshare(os.CLONE_NEWNS | os.CLONE_NEWPID | os.CLONE_NEWIPC | os.CLONE_NEWUTS | os.CLONE_NEWCGROUP)
    child = os.fork()
    if child == 0:
        os.read(begin_in, 1)
        inside()
    os.write(ready_out, str(child).encode())
    os.waitpid(child, 0)
    os._exit(0)


begin_in, begin_out = os.pipe()
ready_in, ready_out = os.pipe()
mapped_in, mapped_out = os.pipe()
home.mkdir(parents=True, exist_ok=True)
for entry in ["", "cgroup.procs", "cgroup.threads", "cgroup.subtree_control"]:
    os.chown(cgroup / entry, base, base)
# The sysfs of the network namespace hides the cgroups below.
tree = os.open(cgroup, os.O_RDONLY)
os.setgroups([])
os.unshare(os.CLONE_NEWNS)
mount("--make-rslave", "/")
mount("-t", "sysfs", "sysfs", "/sys")
# Only the host can open the directory.
mount("-t", "tmpfs", "-o", "mode=0755", "tmpfs", "/srv")
Path("/srv/cilium").mkdir()
mount("--bind", "-o", "ro", view, "/srv/cilium")
helper = os.fork()
if helper == 0:
    os.unshare(os.CLONE_NEWUSER)
    os.write(ready_out, b"user")
    os.read(mapped_in, 1)
    leader()
os.read(ready_in, 16)
for kind in ["uid", "gid"]:
    Path(f"/proc/{helper}/{kind}_map").write_text(f"0 {base} {count}")
os.write(mapped_out, b"1")
init = int(os.read(ready_in, 16))
# The pin is for the host.
host = ["nsenter", "--mount=/proc/1/ns/mnt", "--"]
(home / "user").touch()
subprocess.run([*host, "mount", "--bind", f"/proc/{init}/ns/user", str(home / "user")], check=True)
Path("/run/init-" + name).write_text(str(init))
description = dict(
    version=1,
    unit=name,
    generation=secrets.token_hex(8),
    isolation="userNamespace",
    namespaces=dict(user=str(home / "user"), net=os.environ["NETWORK"]),
    ids=dict(root=dict(uid=base, gid=base)),
)
(home / "next").write_text(json.dumps(description))
(home / "next").chmod(0o644)
(home / "next").rename(home / "worker.json")


def stop(*_):
    (home / "worker.json").unlink(missing_ok=True)
    os.kill(init, signal.SIGKILL)


signal.signal(signal.SIGTERM, stop)
os.mkdir("init", dir_fd=tree)
for pid in [os.getpid(), helper, init]:
    Path(f"/proc/self/fd/{tree}/init/cgroup.procs").write_text(str(pid))
Path(f"/proc/self/fd/{tree}/cgroup.subtree_control").write_text("+cpu +memory +pids")
os.write(begin_out, b"1")
os.waitpid(helper, 0)
subprocess.run([*host, "umount", str(home / "user")], check=True)
