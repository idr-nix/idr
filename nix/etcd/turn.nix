# Turns by which the host members of a cluster restart. Each member's machine
# keeps whose turn it is, also while its own member is down, and serves the
# others on the members' private network.
{top}: let
  inherit (import ./host-names.nix {inherit top;}) peerURL;
in rec {
  # Only privileged processes may bind it.
  port = 1021;
  state = instance: "etcd-turn-${top.idr-lib.shortHash 16 "${instance.cluster}@${instance.name}"}";
  # The machine's own member and the service for the others share the state,
  # and with it the user.
  sharing = instance: {
    User = state instance;
    RuntimeDirectory = state instance;
    RuntimeDirectoryMode = "0700";
    RuntimeDirectoryPreserve = true;
  };
  script = pkgs:
    pkgs.writers.writeNu "idr-etcd-turn" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (pkgs.lib.makeBinPath [pkgs.coreutils pkgs.curl pkgs.netcat pkgs.util-linux])];
    } (builtins.readFile ./turn.nu);

  # systemd stops this unit before the member and starts it after, so that the
  # member's own unit needs no change.
  member = {
    pkgs,
    unit,
    instance,
    metricsURL,
  }: let
    settings = pkgs.writers.writeJSON "etcd-turn.json" {
      inherit (instance) name;
      inherit port;
      unit = "${unit}.service";
      metrics = metricsURL;
      members = peerURL "::1";
      machines = map (name: {
        inherit name;
        address = instance.peers.${name}.address or null;
      }) (builtins.sort builtins.lessThan ([instance.name] ++ builtins.attrNames instance.peers));
      directory = "/run/${state instance}";
    };
  in {
    description = "Take turns to restart etcd member ${instance.cluster}@${instance.name}";
    after = ["${unit}.service"];
    partOf = ["${unit}.service"];
    # A switch reaches this target before it restarts the member, also when this
    # unit is new.
    before = ["sysinit-reactivation.target"];
    wantedBy = ["${unit}.service" "sysinit-reactivation.target" "multi-user.target"];
    # A switch that restarted it for its own change would do so without a turn,
    # and the restart of the member could then find it stopped already.
    restartIfChanged = false;
    stopIfChanged = false;
    serviceConfig =
      sharing instance
      // {
        Type = "exec";
        ExecStart = "-${script pkgs} finish ${settings}";
        ExecStop = "-${script pkgs} take ${settings}";
        RemainAfterExit = true;
        # Longer than any wait in turn.nu.
        TimeoutStopSec = "90s";
      };
  };

  service = pkgs: instance: {
    description = "Answer a member of etcd ${instance.cluster} about its turn to restart";
    unitConfig.CollectMode = "inactive-or-failed";
    # An instance answers one request. A switch that replaced a running one
    # would also close the socket until its end.
    restartIfChanged = false;
    serviceConfig = top.idr-lib.hardening.service (sharing instance
      // {
        Type = "oneshot";
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        TimeoutStartSec = "30s";
        PrivateNetwork = true;
        # A request that is cut short must not fail a deployment.
        ExecStart = "-${script pkgs} serve /run/${state instance} ${pkgs.writers.writeJSON "etcd-${instance.cluster}-members.json" (builtins.mapAttrs (_: peer: peer.address) instance.peers)}";
      });
  };
}
