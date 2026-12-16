# The router and each attached workload exchange private IP packets inside
# endpoint-bound IPv6 tunnels over their existing mesh WireGuard connection.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  hardening = import ../systemd/hardening.nix lib;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  t = import ./options.nix {inherit lib;};
  cfg = config.idr.ipsecRouting;
  mesh = config.idr.mesh;
  ipsecGateway = cfg.gateway != null;
  specs =
    if ipsecGateway
    then cfg.gateway.attachments
    else cfg.attachments;
  ip = import ./addresses.nix {inherit lib;};
  addresses = lib.concatMap (a: a.addresses) (lib.attrValues cfg.attachments);
  # Keep the first spelling and order when gateways share an IPv6 address.
  firstAddress = lib.listToAttrs (map (value: lib.nameValuePair (ip.normalized value) value) addresses);
  localAddresses = map (key: firstAddress.${key}) (lib.unique (map ip.normalized addresses));
  allRoutes = lib.concatMap (a: a.remoteCidrs) (lib.attrValues cfg.attachments);
  fields = {
    addresses = mkOption {type = types.nonEmptyListOf t.address;};
    remoteCidrs = mkOption {type = types.nonEmptyListOf t.network;};
    filterPorts = mkOption {
      type = types.bool;
      default = true;
    };
    inbound = mkOption {
      type = t.rules;
      default = [];
    };
    outbound = mkOption {
      type = t.rules;
      default = [];
    };
    outboundLocal = mkOption {
      type = t.rules;
      default = [];
    };
  };
  unit = config.systemd.unitName;
  namespace = "idr-mesh-netns@${unit}.service";
  routing = "${unit}-ipsec-routing.service";
  runtime = "idr-ipsec-routing-${unit}";
  peersPath = "/var/lib/idr-mesh/shared/${unit}/${lib.replaceStrings [":"] ["-"] mesh.ipv6Prefix}-${mesh.id}/peers";
  range = id:
    top.idr-lib.meshRange {
      inherit (mesh) ipv6Prefix;
      inherit id;
    };
  # Mesh IDs are fixed-width and unique. Hashing keeps interface names within
  # Linux's limit; check for collisions among all attachments on this router.
  device = id: "idri${builtins.substring 0 11 (builtins.hashString "sha256" id)}";
  endpoints =
    lib.mapAttrs (id: a: {
      inherit (a) addresses remoteCidrs;
      peerRange = range id;
      interface = device id;
    })
    specs;
  profile = pkgs.writeText "idr-ipsec-routing.json" (builtins.toJSON {
    gateway = ipsecGateway;
    inherit peersPath endpoints;
    ownRange = range mesh.id;
  });
  helper = "${lib.getExe (pkgs.callPackage ./controller {})} routing";
  check = "${pkgs.coreutils}/bin/test -e /run/${runtime}/ready";
  set = items: "{ ${lib.concatStringsSep ", " (lib.unique items)} }";
  family = f: lib.filter (v: lib.hasInfix ":" v == (f == "ip6"));
  port = p:
    if lib.isInt p
    then toString p
    else "${toString p.from}-${toString p.to}";
  permits = state: field: rules:
    lib.concatMapStrings (r: "${state} ${r.proto} ${field} ${port r.port} accept\n") rules;
  # A new IPsec gateway has no flow history. Its first packet can be the return
  # half of a surviving TCP/UDP conversation. The workload namespace retains
  # conntrack across IPsec gateway changes and enforces who initiated each flow.
  # At the router only a new TCP SYN needs an initiating port permission.
  original = permits (lib.optionalString (!ipsecGateway) "ct direction original ct state { new, established }");
  reply = field: rules:
    if !ipsecGateway
    then permits "ct direction reply ct state established" field rules
    else
      lib.concatMapStrings (r:
        "${r.proto} ${field} ${port r.port} "
        + lib.optionalString (r.proto == "tcp") "tcp flags & (syn|ack) != syn "
        + "accept\n")
      rules;
  # Validate both inner addresses before accepting even conntracked replies.
  # This matters when two different mesh keys are peered to the same router.
  rulesFor = a: id: incoming: let
    permitted =
      if incoming
      then original "dport" a.inbound + reply "sport" a.outbound + reply "dport" a.outboundLocal
      else original "dport" a.outbound + original "sport" a.outboundLocal + reply "sport" a.inbound;
    chain =
      (
        if incoming
        then "from_site_"
        else "to_site_"
      )
      + id;
    local =
      if incoming
      then "daddr"
      else "saddr";
    remote =
      if incoming
      then "saddr"
      else "daddr";
    addresses = lib.concatMapStrings (f: let
      locals = set (family f a.addresses);
      remotes = set (family f a.remoteCidrs);
      errors =
        if f == "ip"
        then "icmp type { destination-unreachable, time-exceeded, parameter-problem }"
        else "icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem }";
      verdict =
        if a.filterPorts
        then "jump ${chain}_ports"
        else "accept";
    in
      lib.optionalString (family f a.addresses != [] && family f a.remoteCidrs != []) ''
        ${f} ${local} ${locals} ${lib.optionalString (!incoming) "${f} daddr ${remotes}"} ${errors} ${
          if ipsecGateway
          then "accept"
          else "ct state related jump errors_${id}_${f}"
        }
        ${f} ${local} ${locals} ${f} ${remote} ${remotes} ${verdict}
      '') ["ip" "ip6"];
  in ''
    chain ${chain} {
      ${addresses}
      counter drop
    }
    ${lib.optionalString a.filterPorts ''
      chain ${chain}_ports {
        ${permitted}
        counter drop
      }
    ''}
  '';
  # A router can report a lower MTU from outside the remote selectors. Its
  # quoted TCP/UDP connection must still match this attachment's permissions.
  errorRules = a: id:
    lib.concatMapStrings (f: let
      locals = set (family f a.addresses);
      remotes = set (family f a.remoteCidrs);
      match = src: dst: field: rules:
        lib.concatMapStrings (r: ''
          ct original ${f} saddr ${src} ct original ${f} daddr ${dst} ct original protocol ${r.proto} ct ${field} ${port r.port} accept
        '')
        rules;
    in
      lib.optionalString (!ipsecGateway && family f a.addresses != [] && family f a.remoteCidrs != []) ''
        chain errors_${id}_${f} {
          ${
          if a.filterPorts
          then ''
            ${match remotes locals "original proto-dst" a.inbound}
            ${match locals remotes "original proto-dst" a.outbound}
            ${match locals remotes "reply proto-dst" a.outboundLocal}
          ''
          else ''
            ct original ${f} saddr ${remotes} ct original ${f} daddr ${locals} accept
            ct original ${f} saddr ${locals} ct original ${f} daddr ${remotes} accept
          ''
        }
          counter drop
        }
      '') ["ip" "ip6"];
  chains = lib.concatStrings (lib.mapAttrsToList (id: a: errorRules a id + rulesFor a id true + rulesFor a id false) specs);
  ipsecGatewayFirewall = ''
    chain forward {
      type filter hook forward priority filter; policy drop;
      ${lib.concatStrings (lib.mapAttrsToList (id: _: ''
        iifname "${device id}" oifname "ipsec0" jump to_site_${id}
        iifname "ipsec0" oifname "${device id}" jump from_site_${id}
      '')
      specs)}
    }
    chain input {
      type filter hook input priority filter; policy accept;
      iifname "idri*" drop
      iifname "ipsec0" drop
    }
  '';
  workloadFirewall = let
    onTunnels = direction: chain:
      lib.concatStrings (lib.mapAttrsToList (id: _: ''
          ${direction}name "${device id}" jump ${chain}_${id}
        '')
        specs);
    protect = f: field: values:
      lib.optionalString (family f values != []) ''
        ${f} ${field} ${set (family f values)} drop
      '';
    protectAddresses = field: lib.concatMapStrings (f: protect f field localAddresses) ["ip" "ip6"];
  in ''
    chain ingress {
      type filter hook prerouting priority -110; policy accept;
      ${onTunnels "iif" "from_site"}
      iifname "lo" accept
      ${protectAddresses "daddr"}
    }
    chain egress {
      # Generation switches may rewrite a SIP or TURN source port in srcnat.
      type filter hook postrouting priority 110; policy accept;
      ${onTunnels "oif" "to_site"}
      oifname "lo" accept
      ${protectAddresses "saddr"}
      ${lib.concatMapStrings (f: protect f "daddr" allRoutes) ["ip" "ip6"]}
    }
    chain forward {
      type filter hook forward priority filter; policy accept;
      iifname "idri*" drop
      oifname "idri*" drop
    }
  '';
in {
  _class = "service";
  key = toString ./routing.nix;
  imports = [top.self.modules.service.mesh];
  options.idr.ipsecRouting = {
    gateway = mkOption {
      type = types.nullOr (types.submodule {
        options.attachments = mkOption {type = types.attrsOf (types.submodule {options = fields;});};
      });
      default = null;
      internal = true;
    };
    attachments = mkOption {
      type = types.attrsOf (types.submodule {options = fields;});
      default = {};
      internal = true;
    };
  };
  options.idr.ipsecAttachment.addresses = mkOption {
    type = types.listOf t.address;
    readOnly = true;
    default = localAddresses;
    description = "Private IP addresses assigned to this workload across its IPsec attachments.";
  };
  config = lib.mkIf (ipsecGateway || cfg.attachments != {}) {
    assertions = [
      {
        assertion = !ipsecGateway || cfg.attachments == {};
        message = "An IPsec router and attachment require separate workload namespaces.";
      }
      {
        assertion = let
          claims = lib.concatLists (lib.mapAttrsToList (id: a: map (cidr: {inherit id cidr;}) a.remoteCidrs) cfg.attachments);
        in
          lib.all (x: lib.all (y: x.id == y.id || !(ip.contains x.cidr y.cidr)) claims) claims;
        message = "IPsec gateways attached to ${unit} must not claim overlapping destination prefixes.";
      }
      {
        assertion = !(lib.any (cidr: lib.any (ip.contains cidr) addresses) allRoutes);
        message = "The private addresses of ${unit} and the destinations of its IPsec gateways must be disjoint.";
      }
      {
        assertion = lib.allUnique (map device (lib.attrNames specs));
        message = "Two IPsec peers on ${unit} have the same tunnel interface name.";
      }
    ];
    idr.mesh.firewall.input = lib.concatStrings (lib.mapAttrsToList (id: _: ''
        iifname "idr-mesh" ip6 saddr ${range id} meta l4proto { 4, 41 } accept
      '')
      specs);
    idr.network.mainTablePrefixes = allRoutes;
    idr.network.nftables.tables.idr_ipsec_routing.content =
      chains
      + (
        if ipsecGateway
        then ipsecGatewayFirewall
        else workloadFirewall
      );

    systemd.service = {
      wants = [routing];
      after = [routing];
      serviceConfig.ExecStartPre = lib.mkBefore [check];
    };
    idr.preset.units.ipsec-routing.enable = false;
    systemd.services =
      lib.genAttrs mesh.units (_: {
        wants = [routing];
        after = [routing];
        serviceConfig.ExecStartPre = lib.mkBefore [check];
      })
      // {
        ipsec-routing = {
          description = "Private IPsec routes of mesh workload ${unit}";
          requires = [namespace "idr-mesh-firewall@${unit}.service"];
          after = [namespace "idr-mesh-firewall@${unit}.service" "idr-mesh-firewall-refresh.service"];
          partOf = [namespace];
          path = [pkgs.iproute2 pkgs.nftables];
          unitConfig = {
            StopWhenUnneeded = true;
            StartLimitIntervalSec = 0;
          };
          serviceConfig = hardening.network {
            Type = "notify";
            ExecStart = "${helper} run ${profile}";
            ExecStopPost = "${helper} clean ${profile}";
            Restart = "on-failure";
            RestartSec = 2;
            NetworkNamespacePath = "/run/idr-mesh-netns/${unit}/namespace";
            RuntimeDirectory = runtime;
            RuntimeDirectoryMode = "0755";
            DynamicUser = false;
            CapabilityBoundingSet = ["CAP_NET_ADMIN"];
            # Routing sets rp_filter and forwarding on the tunnel interfaces.
            ReadWritePaths = ["/proc/sys/net/ipv4/conf" "/proc/sys/net/ipv6/conf"];
          };
        };
      };
  };
}
