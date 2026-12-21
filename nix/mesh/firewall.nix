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
  range = prefix: id: "${prefix}:${lib.concatMapStringsSep ":" (offset: builtins.substring offset 4 id) [0 4 8]}::/96";
  # A port, or a range of ports, in nftables.
  ports = port:
    if lib.isInt port
    then toString port
    else "${toString port.from}-${toString port.to}";
  # One rule for each port or range: a set would refuse those that overlap.
  allowed = source: map (entry: "ip6 saddr ${range source.prefix source.id} meta l4proto ${entry.proto} ct original proto-dst ${ports entry.port} accept") (lib.unique (map (entry: {inherit (entry) proto port;}) source.inbound));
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
  # Removes a table's chains and sets as well, which flushing it would leave.
  table = mark: family: name: content: ''
    table ${family} ${name} {}
    delete table ${family} ${name}
    table ${family} ${name} {
      comment "${mark}"
    ${indented content}}
  '';
  # The workload's WireGuard interface and its links to peers on this machine
  # carry the mesh's traffic. A new connection from there passes only to a
  # port that its peer may connect to, or as the workload's own rules decide;
  # others fail at once instead of timing out. A peer's addresses are its
  # own: WireGuard and the links' firewalls take no other source from it. What
  # a link forwards is the link's firewall's to decide. The workload sends
  # what its own rules do not refuse.
  mesh = name: service: let
    local = range service.ipv6Prefix service.id;
  in
    chain "mesh_input" (
      lines service.firewall.input
      ++ lib.concatMap allowed (sources service)
      # Only tagged MTU echoes addressed to this service, inside WireGuard.
      ++ lib.optional (config.idr.network.enable && mtu.enable && probing ? ${name})
      ''iifname "idr-mesh" ip6 daddr ${local} icmpv6 type echo-request @th,64,64 0x6964722d6d747531 accept''
      # Counted, for whoever looks for a refused connection.
      ++ ["meta l4proto tcp counter reject with tcp reset" "counter reject with icmpx admin-prohibited"]
    )
    ++ chain "input" [
      "type filter hook input priority filter; policy accept;"
      ''iifname != "idr-mesh" iifname != "idrn*" accept''
      ''iifname "idrn*" meta nfproto != ipv6 accept''
      ''iifname "idrn*" ip6 daddr != ${local} accept''
      "ct state established,related accept"
      # Not answered: a reset for a late segment would end its connection.
      "ct state invalid drop"
      "jump mesh_input"
    ]
    ++ chain "output" ([
        "type filter hook output priority filter; policy accept;"
        ''oifname != "idr-mesh" oifname != "idrn*" accept''
        ''oifname "idrn*" meta nfproto != ipv6 accept''
        ''oifname "idrn*" ip6 saddr != ${local} accept''
      ]
      ++ lines service.firewall.output);
  profiles =
    lib.mapAttrs (name: service: let
      alias = "idr-mesh-firewall-${builtins.substring 0 32 (builtins.hashString "sha256" name)}";
      own = lib.optional service.singleton.enable {
        family = "inet";
        name = "idr_singleton";
        content = (import ./singleton-rules.nix {inherit lib;}).workload;
      };
      # Each table's comment tells whose it is and of which rules, so that tables
      # of the same rules stay as they are.
      text = mark:
        table mark "inet" "idr_mesh_firewall" (mesh name service)
        + lib.concatMapStrings (entry: table mark entry.family entry.name (lines entry.content)) own;
      version = builtins.substring 0 32 (builtins.hashString "sha256" (text alias));
    in {
      inherit alias version;
      tables = map (table: {inherit (table) family name;}) ([
          {
            family = "inet";
            name = "idr_mesh_firewall";
          }
        ]
        ++ own);
      # Checked when built, as the system's own ruleset, so that a rule that
      # nftables refuses fails the build instead of the deployment.
      rules = pkgs.writeTextFile {
        name = "idr-mesh-firewall-${builtins.substring 0 16 (builtins.hashString "sha256" name)}.nft";
        text = text "${alias} ${version}";
        checkPhase = ''
          LD_PRELOAD=${pkgs.buildPackages.lklWithFirewall.lib}/lib/liblkl-hijack.so \
            ${lib.getExe' pkgs.buildPackages.nftables "nft"} --check --file $out
        '';
      };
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
      # replaces its tables at once and keeps running, with the connections
      # it has.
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
