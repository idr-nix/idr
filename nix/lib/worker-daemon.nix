# In a worker's PID namespace the start command forks the daemon and
# waits for its READY before returning. Only the host writes the PID file.
isolated: settings:
settings
// (
  if isolated
  then {
    Type = "forking";
    PIDFile = "/run/idr-kubernetes-runtime/%n.pid";
    NotifyAccess = "main";
    # Limit setup on the host. Joining the worker's user and mount
    # namespaces gives the daemon its own privileges and filesystem view.
    PrivateMounts = true;
    ProtectSystem = "full";
    CapabilityBoundingSet = [
      "CAP_CHOWN"
      "CAP_DAC_OVERRIDE"
      "CAP_FOWNER"
      "CAP_KILL"
      "CAP_SETGID"
      "CAP_SETUID"
      "CAP_SYS_ADMIN"
      "CAP_SYS_CHROOT"
      "CAP_SYS_PTRACE"
    ];
  }
  else {Type = "notify";}
)
