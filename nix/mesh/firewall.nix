{
  setupExe,
  meshServices,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.idr.mesh;
  mtu = config.idr.network.wireguardMTU;
  probing = lib.groupBy (d: d.namespace) (lib.filter (d: d.enable && d.interface == "idr-mesh") (lib.attrValues mtu.interfaces));
  # The addresses of a service's instances.
  address = prefix: id: "${prefix}:${lib.concatMapStringsSep ":" (offset: builtins.substring offset 4 id) [0 4 8]}::";
  # A port, or a range of ports, in nftables.
  ports = port:
    if lib.isInt port
    then toString port
    else "${toString port.from}-${toString port.to}";
  # One rule for each port or range: a set would refuse those that overlap.
  grants = source: let
    peer = address source.prefix source.id;
  in
    lib.unique (map (entry: {
        inherit peer;
        inherit (entry) proto;
        rule = "ct original proto-dst ${ports entry.port} accept";
      })
      source.inbound);
  direct = entry: "ip6 saddr ${entry.peer}/96 meta l4proto ${entry.proto} ${entry.rule}";
  # Peers over WireGuard, and linked ones, in the workload's mesh or others,
  # whose clusters give their prefixes. A cluster that is not declared fails
  # an assertion instead.
  sources = service:
    lib.filter (source: source.prefix != null && source.inbound != []) (
      lib.mapAttrsToList (id: peer: {
        inherit id;
        inbound = peer.activeInbound;
        prefix = service.ipv6Prefix;
      })
      service.peers
      ++ lib.mapAttrsToList (id: link: {
        inherit id;
        inbound = link.activeInbound;
        prefix = cfg.etcd.${link.cluster}.ipv6Prefix or null;
      })
      service.links
    );
  lines = text: lib.filter (line: line != "") (lib.splitString "\n" text);
  indented = lib.concatMapStrings (line: "  ${line}\n");
  chain = name: body: ["chain ${name} {"] ++ map (line: "  ${line}") body ++ ["}"];
  digest = text: builtins.substring 0 32 (builtins.hashString "sha256" text);
  # Removes a table's chains and sets as well, which flushing it would leave.
  table = mark: family: name: content: ''
    table ${family} ${name} {}
    delete table ${family} ${name}
    table ${family} ${name} {
      comment "${mark}"
    ${indented content}}
  '';
  # The workload's WireGuard interface and its links to peers on this machine
  # carry the mesh's traffic. WireGuard and the links' firewalls accept
  # only a peer's own addresses as the source of its traffic. What
  # a link forwards is the link's firewall's to decide. The workload sends
  # what its own rules do not refuse.
  mesh = name: service: let
    local = "${address service.ipv6Prefix service.id}/96";
    attached = service.dynamic or false;
    meshRange = "${service.ipv6Prefix}::/48";
    inbound = lib.groupBy (entry: entry.proto) (lib.concatMap grants (sources service));
    # Every original UDP datagram needs the current grants. Look up its
    # service once, ignoring the low 32 bits that distinguish replicas.
    udp = lib.groupBy (entry: entry.peer) (inbound.udp or []);
    peers = lib.imap0 (i: peer: {
      inherit peer;
      name = "udp_${toString i}";
    }) (lib.attrNames udp);
    indexed = lib.length peers > 1;
    reject = "counter reject with icmpx admin-prohibited";
  in
    lib.optionals indexed (
      lib.concatMap (p: chain p.name (map (entry: entry.rule) udp.${p.peer})) peers
      ++ [
        "map udp_peers {"
        "  type ipv6_addr : verdict"
        "  elements = { ${lib.concatMapStringsSep ", " (p: "${p.peer} : jump ${p.name}") peers} }"
        "}"
      ]
    )
    ++ chain "mesh_input" (
      lines service.firewall.input
      ++ (
        if indexed
        then ["meta l4proto udp ip6 saddr & ffff:ffff:ffff:ffff:ffff:ffff:: vmap @udp_peers"]
        else map direct (inbound.udp or [])
      )
      # A UDP miss skips all TCP grants. Keep all rejection counters in
      # mesh_input, the chain that idr-mesh status reads.
      ++ lib.optional (inbound ? tcp) "meta l4proto udp ${reject}"
      ++ map direct (inbound.tcp or [])
      # Only tagged MTU echoes addressed to this service, inside WireGuard.
      ++ lib.optional (config.idr.network.enable && mtu.enable && (attached || probing ? ${name}))
      ''iifname "idr-mesh" ip6 daddr ${local} icmpv6 type echo-request @th,64,64 0x6964722d6d747531 accept''
      ++ ["meta l4proto tcp counter reject with tcp reset" reject]
    )
    ++ chain "input" ([
        "type filter hook input priority filter; policy accept;"
      ]
      ++ lib.optionals attached [
        ''iifname "idr-mesh" ip6 daddr != ${local} drop''
        ''iifname != { "lo", "idr-mesh" } ip6 daddr ${meshRange} drop''
        ''iifname != { "lo", "idr-mesh" } ip6 saddr ${meshRange} drop''
      ]
      ++ [
        ''iifname != "idr-mesh" iifname != "idrn*" accept''
        ''iifname "idrn*" meta nfproto != ipv6 accept''
        ''iifname "idrn*" ip6 daddr != ${local} accept''
        # A peer can keep an answered UDP flow alive after its grant is withdrawn.
        "ct state established,related meta l4proto != udp accept"
        "ct state established,related ct direction reply accept"
        # Not answered: a reset for a late segment would end its connection.
        "ct state invalid drop"
        "jump mesh_input"
      ])
    ++ lib.optionals attached (chain "forward" [
      "type filter hook forward priority filter; policy accept;"
      ''iifname "idr-mesh" drop''
      ''oifname "idr-mesh" drop''
    ])
    ++ chain "output" ([
        "type filter hook output priority filter; policy accept;"
      ]
      ++ lib.optionals attached [
        ''oifname "idr-mesh" ip6 saddr != ${local} drop''
        ''oifname != { "lo", "idr-mesh" } ip6 daddr ${meshRange} reject''
        ''oifname != { "lo", "idr-mesh" } ip6 saddr ${meshRange} reject''
      ]
      ++ [
        ''oifname != "idr-mesh" oifname != "idrn*" accept''
        ''oifname "idrn*" meta nfproto != ipv6 accept''
        ''oifname "idrn*" ip6 saddr != ${local} accept''
      ]
      ++ lines service.firewall.output);
  profiles =
    lib.mapAttrs (name: service: let
      alias = "idr-mesh-firewall-${digest name}";
      # Each table's comment tells whose it is and of which rules, so that a
      # table of the same rules stays as it is while another one changes. The
      # permits of a singleton's lease are in such a table.
      declared = family: tableName: content: let
        version = digest (table alias family tableName content);
      in {
        inherit family version;
        name = tableName;
        # Checked when built, as the system's own ruleset, so that a rule that
        # nftables refuses fails the build instead of the deployment.
        rules = pkgs.writeTextFile {
          name = "idr-mesh-firewall-${builtins.substring 0 16 (digest name)}.nft";
          text = table "${alias} ${version}" family tableName content;
          checkPhase = ''
            LD_PRELOAD=${pkgs.buildPackages.lklWithFirewall.lib}/lib/liblkl-hijack.so \
              ${lib.getExe' pkgs.buildPackages.nftables "nft"} --check --file $out
          '';
        };
      };
    in {
      inherit alias;
      tables =
        [(declared "inet" "idr_mesh_firewall" (mesh name service))]
        ++ lib.optional service.singleton.enable (declared "inet" "idr_singleton" (lines (import ./singleton-rules.nix {inherit lib;}).workload));
    })
    meshServices;
  profile = name: pkgs.writeText "idr-mesh-firewall.json" (builtins.toJSON profiles.${name});
  capabilities = {
    CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_SYS_ADMIN" "CAP_DAC_OVERRIDE"];
    NoNewPrivileges = true;
  };
in {
  config = lib.mkIf cfg.enable {
    environment.etc = lib.mapAttrs' (name: _: lib.nameValuePair "idr-mesh/firewall/${name}.json" {source = profile name;}) meshServices;
    assertions = [
      {
        assertion = !(lib.hasInfix builtins.storeDir config.systemd.units."idr-mesh-firewall@.service".text);
        message = "idr-mesh-firewall@.service must hold no store path: a deployment would reload its instances, also of workloads that it stops.";
      }
    ];
    systemd.services = {
      # The transport can restart while the namespace stays. Its
      # firewall remains in force throughout the restart.
      "idr-mesh-firewall@" = {
        description = "Mesh firewall for %i";
        bindsTo = ["idr-mesh-netns@%i.service"];
        after = ["idr-mesh-netns@%i.service"];
        partOf = ["idr-mesh-netns@%i.service"];
        enableDefaultPath = false;
        environment = lib.mapAttrs (_: _: null) config.systemd.globalEnvironment;
        unitConfig = {
          StopWhenUnneeded = true;
          StartLimitIntervalSec = 0;
        };
        serviceConfig =
          capabilities
          // {
            Type = "oneshot";
            RemainAfterExit = true;
            # Leaves the file that tells the workload's start that the
            # firewall is there; see shared.nix.
            ExecStart = "${setupExe} firewall apply %i";
            ExecStopPost = "${setupExe} firewall unmark %i";
            # A workload's start waits for this.
            TimeoutStartSec = "1min";
            Restart = "on-failure";
            RestartSec = "5s";
          };
      };
      # A deployment's rules, for the workloads that have a namespace: each
      # replaces its tables at once and keeps its TCP connections.
      idr-mesh-firewall-refresh = {
        description = "Mesh firewalls of the current configuration";
        wantedBy = ["multi-user.target"];
        restartTriggers = [(pkgs.writeText "idr-mesh-firewall.json" (builtins.toJSON profiles))];
        # A restart would wait for all replicas to stop, while a rolling
        # restart needs the first replica back before stopping the next one.
        reloadIfChanged = true;
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig =
          capabilities
          // {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${setupExe} firewall refresh";
            ExecReload = "${setupExe} firewall refresh";
            # Workloads that a deployment restarts wait for this.
            TimeoutStartSec = "5min";
            Restart = "on-failure";
            RestartSec = "30s";
          };
      };
    };
  };
}
