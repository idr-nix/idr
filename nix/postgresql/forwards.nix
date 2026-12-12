# Patroni reaches etcd's members over HTTPS from the workload, which cannot
# connect to its own host, where a member may run. Each member's name
# resolves, in the workload's units, to a loopback address of the workload,
# where a socket takes the connection and the host forwards it, still
# encrypted, to the member: Patroni checks the member's certificate for its
# real name. Other names resolve through the mesh's DNS, not the host's
# /etc/hosts.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  shared = import ./shared.nix {inherit top lib config systemdPackage;};
  inherit (shared) pkgs unit instance;
  namespace = "idr-mesh-netns@${unit}.service";
  endpoints = lib.imap0 (index: endpoint: endpoint // {inherit index;}) (lib.unique config.idr.postgresql.etcd.endpoints);
  names = lib.unique (map (endpoint: endpoint.domain) endpoints);
  addresses = lib.listToAttrs (lib.imap0 (index: name: lib.nameValuePair name "127.0.0.${toString (index + 2)}") names);
  hosts = pkgs.writeText "${instance}-hosts" (''
      127.0.0.1 localhost
      ::1 localhost
    ''
    + lib.concatMapStrings (name: "${addresses.${name}} ${name}\n") names);
  socketName = endpoint: "etcd-${toString endpoint.index}";
  sockets = map (endpoint: "${unit}-${socketName endpoint}.socket") endpoints;
  resolved = {
    wants = sockets;
    after = sockets;
    serviceConfig.BindReadOnlyPaths = ["${hosts}:/etc/hosts"];
  };
in {
  config = {
    assertions = [
      {
        assertion = lib.length names <= 250;
        message = "idr.postgresql.etcd.endpoints of service ${unit}: at most 250 names.";
      }
    ];

    systemd.service = resolved;
    systemd.services =
      lib.genAttrs config.idr.mesh.units (_: resolved)
      // lib.listToAttrs (map (endpoint:
        lib.nameValuePair (socketName endpoint) {
          description = "Forward ${unit}'s connections to ${endpoint.domain}:${toString endpoint.port}";
          requires = ["${unit}-${socketName endpoint}.socket"];
          after = ["${unit}-${socketName endpoint}.socket"];
          serviceConfig = {
            ExecStart = "${systemdPackage}/lib/systemd/systemd-socket-proxyd ${endpoint.domain}:${toString endpoint.port}";
            DynamicUser = true;
            RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
          };
        })
      endpoints);
    systemd.sockets = lib.listToAttrs (map (endpoint:
      lib.nameValuePair (socketName endpoint) {
        description = "${endpoint.domain}:${toString endpoint.port} for ${unit}";
        bindsTo = [namespace];
        after = [namespace];
        partOf = [namespace];
        # The namespace starts after the basic system, which waits for
        # sockets by default.
        unitConfig.DefaultDependencies = false;
        before = ["shutdown.target"];
        conflicts = ["shutdown.target"];
        listenStreams = ["${addresses.${endpoint.domain}}:${toString endpoint.port}"];
        socketConfig = {
          NetworkNamespacePath = "/run/idr-mesh-netns/${unit}/namespace";
          FreeBind = true;
        };
      })
    endpoints);
  };
}
