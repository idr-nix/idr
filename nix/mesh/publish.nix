{
  setupExe,
  reloadStep,
  meshServices,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.idr.mesh;
  meshPrefixes = lib.concatMapStringsSep ", " (cluster: "${cluster.ipv6Prefix}::/48") (lib.attrValues cfg.etcd);
  # The workload end of each link. The host ends start with idrp.
  device = "idr-publish";
  publishing =
    lib.mapAttrs (name: service: let
      hash = builtins.hashString "sha256" name;
      subnet = lib.concatStringsSep ":" (lib.genList (index: builtins.substring (index * 4) 4 hash) 4);
      # A /31 in the IPv4 /16 prefix.
      pair = lib.mod (lib.fromHexString (builtins.substring 16 4 hash)) 32768;
      ipv4 = last: "${cfg.published.ipv4Prefix}.${toString (pair / 128)}.${toString (lib.mod pair 128 * 2 + last)}";
    in {
      inherit hash;
      ports = lib.unique (map (entry: {inherit (entry) proto port;}) service.publish);
      entries = service.publish;
      # What the workload may open to the internet, as nftables matches.
      outbound =
        lib.optionals service.internet.enable
        (lib.concatMap allowed service.internet.allow ++ map resolver (lib.take 2 cfg.internet.nameservers));
      interface = "idrp${builtins.substring 0 11 hash}";
      alias = "idr-mesh-publish-${hash}";
      hostAddress6 = "${cfg.published.ipv6Prefix}:${subnet}:0001";
      workloadAddress6 = "${cfg.published.ipv6Prefix}:${subnet}:0002";
      hostAddress4 = ipv4 0;
      workloadAddress4 = ipv4 1;
      hostMac = "02:00:00:00:00:01";
      workloadMac = "02:00:00:00:00:02";
    })
    (lib.filterAttrs (_: service: service.publish != [] || service.internet.enable) meshServices);
  family = address:
    if lib.hasInfix ":" address
    then "ip6"
    else "ip";
  # One match per address family of the destinations.
  allowed = entry: let
    dport = "${entry.proto} dport ${ports entry.port}";
  in
    if entry.destinations == []
    then [dport]
    else
      lib.mapAttrsToList (family: addresses: "${family} daddr { ${lib.concatStringsSep ", " addresses} } ${dport}")
      (lib.groupBy family entry.destinations);
  resolver = address: "${family address} daddr ${address} meta l4proto { tcp, udp } th dport 53";
  reachable = address:
    builtins.match "[0-9a-fA-F:.]+" address
    != null
    && !(lib.hasPrefix "127." address)
    && address != "::1"
    && builtins.match "[fF][eE][89abAB][0-9a-fA-F]:.*" address == null;
  range = port:
    if lib.isInt port
    then {
      from = port;
      to = port;
    }
    else port;
  # A port, or a range of ports, in nftables.
  ports = port:
    if lib.isInt port
    then toString port
    else "${toString port.from}-${toString port.to}";
  elements = entries: lib.concatMapStringsSep ", " (entry: "${entry.proto} . ${ports entry.port}") (lib.unique (map (entry: {inherit (entry) proto port;}) entries));
  # Ports open to any client, and rules for those open to some sources only.
  open = link: lib.filter (entry: entry.sources == []) link.entries;
  restricted = link:
    lib.concatMapStrings (entry:
      lib.concatStrings (lib.mapAttrsToList (family: addresses: let
        daddr =
          if family == "ip6"
          then link.workloadAddress6
          else link.workloadAddress4;
      in ''
        iifname "${device}" ct state new ${family} saddr { ${lib.concatStringsSep ", " addresses} } ${family} daddr ${daddr} meta l4proto ${entry.proto} ct original proto-dst ${ports entry.port} accept
      '') (lib.groupBy family entry.sources)))
    (lib.filter (entry: entry.sources != []) link.entries);
  # The workload accepts new connections only to its published ports, by the
  # port that they arrived on, which the workload may redirect inside; and it
  # opens new connections through the link only as its internet access
  # allows, although its default route leads there. Other connections fail at
  # once instead of timing out.
  firewall = link:
    pkgs.writeText "idr-mesh-publish-${link.hash}.nft" ''
      add table inet idr_mesh_publish { comment "${link.alias}"; }
      flush table inet idr_mesh_publish
      table inet idr_mesh_publish {
        chain input {
          type filter hook input priority filter; policy accept;
          iifname "${device}" ct state established,related accept
          ${lib.optionalString (open link != []) ''
        iifname "${device}" ct state new ip6 daddr ${link.workloadAddress6} meta l4proto . ct original proto-dst { ${elements (open link)} } accept
        iifname "${device}" ct state new ip daddr ${link.workloadAddress4} meta l4proto . ct original proto-dst { ${elements (open link)} } accept
      ''}
          ${restricted link}
          iifname "${device}" drop
        }

        chain output {
          type filter hook output priority filter; policy accept;
          oifname "${device}" ct state established,related accept
          ${lib.optionalString (link.outbound != []) ''
        # Mesh addresses without a peer route are no internet destination.
        oifname "${device}" ip6 daddr { ${meshPrefixes} } reject
      ''}
          ${lib.concatMapStrings (match: ''
          oifname "${device}" ct state new ${match} accept
        '')
        link.outbound}
          oifname "${device}" reject
        }

        chain forward {
          type filter hook forward priority filter; policy accept;
          iifname "${device}" drop
          oifname "${device}" drop
        }
      }
    '';
  inventory = name: link:
    pkgs.writeText "idr-mesh-publish-${link.hash}.json" (builtins.toJSON {
      services.${name} = builtins.removeAttrs link ["hash" "ports" "entries" "outbound"] // {firewall = firewall link;};
    });
  # Connections to a published port of any host address go to its workload,
  # keeping their source address. Connections that a workload may open to the
  # internet leave with the host's address. Workloads cannot connect to the
  # host.
  hostRules = ''
    chain prerouting {
      type nat hook prerouting priority dstnat; policy accept;
      ${lib.concatStrings (lib.mapAttrsToList (_: link:
      lib.concatMapStrings (entry: ''
        iifname != "idrp*" fib daddr type local meta nfproto ipv6 ${entry.proto} dport ${ports entry.port} dnat ip6 to ${link.workloadAddress6}
        iifname != "idrp*" fib daddr type local meta nfproto ipv4 ${entry.proto} dport ${ports entry.port} dnat ip to ${link.workloadAddress4}
      '')
      link.ports)
    publishing)}
    }

    chain postrouting {
      type nat hook postrouting priority srcnat; policy accept;
      ${lib.concatStrings (lib.mapAttrsToList (_: link:
      lib.optionalString (link.outbound != []) ''
        ip6 saddr ${link.workloadAddress6} oifname != "idrp*" masquerade
        ip saddr ${link.workloadAddress4} oifname != "idrp*" masquerade
      '')
    publishing)}
    }

    chain input {
      type filter hook input priority filter; policy accept;
      iifname "idrp*" ct state new drop
    }
  '';
  # Not into other workloads' links, which only their peers reach.
  forwardRules = lib.concatStrings (lib.mapAttrsToList (_: link:
    lib.concatMapStrings (match: ''
      iifname "${link.interface}" oifname != "idrp*" ${match} accept
    '')
    link.outbound)
  publishing);
  # Every workload needs its instance of the template, which finds no
  # inventory when it neither publishes ports nor has internet access. Any
  # change of the template, as of a workload's ports or internet access or an
  # update of nixpkgs, reloads the running instances, which apply their links
  # in place, and the workloads keep running.
  command = action: "${setupExe} publish ${action} -- %i /etc/idr-mesh/publish/%i.json /run/idr-mesh-publish/%i/state.json";
  marked = "${pkgs.coreutils}/bin/install -D --mode=0644 /dev/null /run/idr-mesh-steps/%i/publish";
  unmarked = "${pkgs.coreutils}/bin/rm --force /run/idr-mesh-steps/%i/publish";
  inventories = pkgs.writeText "idr-mesh-publish.json" (builtins.toJSON (lib.mapAttrs inventory publishing));
  publishServices = {
    "idr-mesh-publish@" = {
      # With reloadIfChanged, a changed trigger reloads.
      restartTriggers = [inventories];
      reloadIfChanged = true;
      description = "Mesh published ports and internet access for %i";
      bindsTo = ["idr-mesh-netns@%i.service"];
      after = ["idr-mesh-netns@%i.service"];
      partOf = ["idr-mesh-netns@%i.service"];
      unitConfig = {
        StopWhenUnneeded = true;
        StartLimitIntervalSec = 0;
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # The file tells the workload's start that the link works; see
        # shared.nix. A reload that fails restarts the link.
        ExecStartPre = unmarked;
        ExecStart = command "create-link";
        ExecStartPost = marked;
        ExecReload = "${reloadStep} %n /run/idr-mesh-steps/%i/publish ${command "create-link"}";
        ExecStopPost = [
          unmarked
          (command "remove-link")
        ];
        # A link that fails while the workload runs comes back by itself.
        Restart = "on-failure";
        RestartSec = "5s";
        RuntimeDirectory = "idr-mesh-publish/%i";
        RuntimeDirectoryMode = "0700";
        CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_SYS_ADMIN" "CAP_DAC_OVERRIDE"];
        NoNewPrivileges = true;
        UMask = "0077";
      };
    };
  };
  uniqueField = field: lib.allUnique (lib.mapAttrsToList (_: link: link.${field}) publishing);
  published = lib.concatMap (link: link.ports) (lib.attrValues publishing);
  overlap = a: b: a.proto == b.proto && (range a.port).from <= (range b.port).to && (range b.port).from <= (range a.port).to;
  disjoint = entries:
    entries
    == []
    || !(lib.any (overlap (lib.head entries)) (lib.tail entries)) && disjoint (lib.tail entries);
in {
  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      environment.etc = lib.mapAttrs' (name: link:
        lib.nameValuePair "idr-mesh/publish/${name}.json" {source = inventory name link;})
      publishing;
      systemd.services = publishServices;
      # networkd leaves veths alone; dhcpcd would configure the host ends.
      networking.dhcpcd.denyInterfaces = ["idrp*"];
    }

    (lib.mkIf (publishing != {}) {
      assertions = [
        {
          assertion = config.networking.nftables.enable && config.networking.firewall.filterForward;
          message = "Publishing mesh ports and internet access need the nftables firewall with networking.firewall.filterForward, which the base preset enables.";
        }
        {
          assertion = lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.17";
          message = "Publishing mesh ports and internet access need Linux 6.17 or later, for per-interface IPv6 forwarding.";
        }
        {
          assertion = lib.all (link: link.outbound == []) (lib.attrValues publishing) || cfg.internet.nameservers != [];
          message = "Mesh internet access needs idr.mesh.internet.nameservers, which defaults to networking.nameservers.";
        }
        {
          assertion = lib.all (link: link.outbound == []) (lib.attrValues publishing) || lib.all reachable (lib.take 2 cfg.internet.nameservers);
          message = "idr.mesh.internet.nameservers must be IP addresses that workloads reach through the host: not loopback or link-local, and without a port, interface or name.";
        }
        {
          assertion = disjoint published;
          message = "Published mesh ports and port ranges must not overlap: each port and protocol belongs to one workload of the machine.";
        }
        {
          # Otherwise a declaration without sources would open a restricted port.
          assertion = lib.all (link: lib.all (entries: lib.length (lib.unique (map (entry: lib.sort lib.lessThan entry.sources) entries)) == 1) (lib.attrValues (lib.groupBy (entry: "${entry.proto}/${builtins.toJSON entry.port}") link.entries))) (lib.attrValues publishing);
          message = "A workload's declarations of one published port must list the same sources.";
        }
        {
          assertion = uniqueField "interface" && uniqueField "hostAddress6" && uniqueField "hostAddress4";
          message = "Mesh publish links must have distinct interface names and addresses.";
        }
      ];

      # Forward to the links without making the host an IPv6 router, which
      # would stop it from accepting router advertisements. The firewall only
      # forwards the published connections and those that internet access
      # allows.
      boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = 1;
        "net.ipv6.conf.all.force_forwarding" = 1;
        "net.ipv6.conf.default.force_forwarding" = 1;
      };
      networking.firewall.extraForwardRules = forwardRules;
      networking.nftables.tables.idr_mesh_publish = {
        family = "inet";
        content = hostRules;
      };
    })
  ]);
}
