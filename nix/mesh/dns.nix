{
  setupExe,
  meshServices,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  profiles = config.idr.network.dns.profiles;
  readerGroup = "idr-mesh-dns-readers";
  services = lib.mapAttrs (name: service: let
    hash = builtins.hashString "sha256" name;
  in
    profiles.${name}
    // {
      inherit hash;
      inherit (service) srv;
      zone = "/run/idr-mesh-dns/zones/${hash}/mesh.zone";
      namesZone = "/run/idr-mesh-dns/zones/${hash}/names.zone";
    })
  meshServices;
  # The zones of the services each workload reaches through a linked peer,
  # which that peer's netd writes.
  routed = lib.mapAttrs (name: service:
    lib.concatMapAttrs (_: link:
      lib.genAttrs link.reaches (route: let
        # An apply from the previous router can finish after a route moves.
        file = builtins.hashString "sha256" (builtins.toJSON [link.workload route]);
      in {
        router = link.workload;
        zone = "/run/idr-mesh-dns/zones/${services.${name}.hash}/routed-${file}.zone";
      }))
    service.links)
  meshServices;

  prepare = "+${setupExe} prepare-zones";
  file = zone: origin: ''
    file ${zone} ${origin} {
      reload 1s
    }
    loadbalance weighted ${zone}.weights {
      reload 1s
    }
  '';
  privateNames = name: service: let
    declared = lib.concatLists (lib.mapAttrsToList (id: peer:
      map (alias: {
        inherit id alias;
      })
      peer.names) (service.peers // service.links));
    exact = lib.filter (entry: !(lib.hasPrefix "*." entry.alias)) declared;
    wild =
      lib.sort (a: b: lib.stringLength a.alias > lib.stringLength b.alias)
      (lib.filter (entry: lib.hasPrefix "*." entry.alias) declared);
    suffix = entry: (lib.removePrefix "*" entry.alias) + ".";
    matchExact = "name() in [${lib.concatMapStringsSep "," (entry: "'${entry.alias}.'") exact}]";
    matchWild = entry: "name() endsWith '${suffix entry}'";
    pattern = entry: builtins.replaceStrings ["."] ["[.]"] (suffix entry);
  in
    if declared == []
    then null
    else {
      condition = lib.concatStringsSep " || " (lib.optional (exact != []) matchExact ++ map matchWild wild);
      # Match exact names before wildcards, even when the more specific
      # service has no available instances. Use a distinct owner for a
      # wildcard CNAME so weighted answers keep their service's owner.
      body = ''
        rewrite continue rcode regex .* NXDOMAIN SERVFAIL
        ${lib.concatMapStringsSep "\n" (e: "rewrite stop name exact ${e.alias}. ${e.id}.mesh.") exact}
        ${lib.concatMapStringsSep "\n" (e: "rewrite stop name regex ^.+${pattern e}$ wildcard.${e.id}.mesh. answer auto") wild}
        ${file services.${name}.namesZone "."}
      '';
    };
  inventory = pkgs.writeText "idr-mesh-dns.json" (builtins.toJSON {inherit services routed;});
in {
  config = lib.mkIf (config.idr.mesh.enable && meshServices != {}) {
    idr.network.providers =
      lib.mapAttrs (name: s: {
        enabled = config.systemd.services.${name}.enable;
        path = "/run/idr-mesh-netns/${name}/namespace";
        public = "/run/netns/idr-mesh-${name}";
        reservedTables = ["idr_mesh_firewall" "idr_singleton"];
        protected = lib.mapAttrsToList (_: c: "${c.ipv6Prefix}::/48") config.idr.mesh.etcd;
        privateNames = privateNames name s;
        zones =
          {mesh = file services.${name}.zone "mesh";}
          // lib.mapAttrs' (id: r: lib.nameValuePair "${id}.mesh" (file r.zone "${id}.mesh")) routed.${name};
      })
      meshServices;
    environment.etc."idr-mesh/dns.json".source = inventory;
    idr.privateGroups = [
      {
        name = readerGroup;
        owner = "mesh DNS";
      }
    ];
    systemd.tmpfiles.rules = [
      "d /run/idr-mesh-dns 0750 root ${readerGroup} -"
      "d /run/idr-mesh-dns/zones 0750 root ${readerGroup} -"
    ];
    systemd.services.idr-network-dns-zones.restartTriggers = [inventory];
    systemd.services.idr-network-dns = {
      serviceConfig = {
        Group = readerGroup;
        # The privileged preparation step creates missing zones. CoreDNS
        # only has read access through the reader group.
        ReadWritePaths = ["/run/idr-mesh-dns"];
        ExecStartPre = [prepare];
        ExecReload = lib.mkBefore [prepare];
      };
    };
  };
}
