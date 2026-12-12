{
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  cfg = config.idr.network.physical;
  units = import ./units.nix {inherit config lib;};
  ssh = config.services.openssh;
  inherit (import ./ports.nix {inherit lib;}) disjoint overlap publish;
  sshPorts =
    if ssh.listenAddresses == []
    then ssh.ports
    else
      lib.unique (lib.concatMap (a:
        if a.port == null
        then ssh.ports
        else [a.port])
      ssh.listenAddresses);
  listeners =
    cfg.reservedPorts
    ++ map (port: {
      inherit port;
      proto = "tcp";
    }) (lib.optionals ssh.enable sshPorts)
    ++ lib.optional (config.idr.mesh.enable or false) {
      proto = "udp";
      port = config.idr.mesh.portRange;
    };
  # The table files that changed are replaced together. Leave other tables
  # alone, in particular the live expiry sets of IPsec singleton gateways.
  tables = pkgs.linkFarm "idr-physical-firewall" (lib.mapAttrsToList (name: body: {
      inherit name;
      path = pkgs.writeTextFile {
        name = "${name}.nft";
        text = ''
          table inet ${name} {
            ${body}
          }
        '';
        checkPhase = ''
          LD_PRELOAD=${pkgs.buildPackages.lklWithFirewall.lib}/lib/liblkl-hijack.so \
            ${lib.getExe' pkgs.buildPackages.nftables "nft"} --check --file "$out"
        '';
      };
    })
    cfg.tables);
  nativeUdp = map (entry: entry.port) (lib.filter (entry: entry.proto == "udp") listeners);
  udpMap = pkgs.writeText "published-udp.json" (builtins.toJSON (cfg.udpPorts // {native = nativeUdp;}));
  profiles = pkgs.linkFarm "idr-physical-publish" cfg.publishProfiles;
  firewall = pkgs.writers.writeNu "idr-physical-firewall" ''
    source ${./prune-udp.nu}
    source ${./firewall.nu}

    def "main apply" [] {
      cd /run/idr-physical-firewall
      touch pending
      ${cfg.prepareRootLink}
      prepare-links ${profiles}
      commit-tables ${tables} ${profiles} ${udpMap}
      ${cfg.retireRootLink}
      retire-links
      rm --force pending
    }

    def "main retry" [] {
      cd /run/idr-physical-firewall
      if ("pending" | path exists) {
        print reload
      } else if ("draining" | path exists) {
        retire-links
      }
    }

    def main [] {}
  '';
  # The reload also takes this lock, so request it after the retry releases it.
  locked = "${pkgs.util-linux}/bin/flock /run/idr-physical/publish.lock ${firewall}";
  retry = pkgs.writers.writeNu "idr-physical-firewall-retry" ''
    if (^${locked} retry | str trim) == "reload" {
      ^${config.systemd.package}/bin/systemctl reload-or-restart idr-physical-firewall.service
    }
  '';
  path = [pkgs.coreutils pkgs.conntrack-tools pkgs.nftables pkgs.iproute2 pkgs.util-linux];
in {
  options.idr.network.physical = {
    publishProfiles = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = {};
      internal = true;
    };
    prepareRootLink = lib.mkOption {
      type = lib.types.lines;
      default = "";
      internal = true;
    };
    retireRootLink = lib.mkOption {
      type = lib.types.lines;
      default = "";
      internal = true;
    };
    reservedPorts = lib.mkOption {
      internal = true;
      inherit (publish) type;
      default = [];
    };
    extraInputRules = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Additional nftables input rules in the physical namespace.";
    };
    udpPorts = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf ((import ./ports.nix {inherit lib;}).ports "UDP port or range").type);
      default = {};
      internal = true;
    };
    publishedPorts = lib.mkOption {
      inherit (publish) type;
      default = [];
      internal = true;
    };
    extraForwardRules = lib.mkOption {
      type = lib.types.lines;
      default = "";
      internal = true;
    };
    tables = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = {};
      internal = true;
    };
  };
  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [
        {
          assertion = disjoint cfg.publishedPorts && !lib.any (entry: lib.any (overlap entry) listeners) cfg.publishedPorts;
          message = "A physical uplink port may belong to only one root or mesh service, and must be distinct from SSH, mesh transport and IKE listeners.";
        }
      ];
      idr.network.physical.tables.idr_physical = ''
        chain input {
          type filter hook input priority filter; policy drop;
          iifname "lo" accept
          ct state established,related accept
          meta l4proto 58 accept comment "ICMPv6"
          ip protocol icmp accept
          ${units.uplinkRules "iif" "udp sport 67 udp dport 68 accept"}
          ${units.uplinkRules "iif" "udp sport 547 udp dport 546 accept"}
          ${lib.optionalString (ssh.enable && ssh.openFirewall && sshPorts != []) (units.uplinkRules "iif" "tcp dport { ${lib.concatMapStringsSep ", " toString sshPorts} } accept")}
          ${cfg.extraInputRules}
        }
        # Only forwarded connections can initiate TCP/UDP on a publish veth.
        # The physical DNAT transaction is the ingress ACL for both receivers.
        chain output {
          type filter hook output priority filter; policy accept;
          oifname { "idrp*", "idr-root" } meta l4proto { tcp, udp } ct state new reject
        }
        ${lib.optionalString (cfg.udpPorts != {} && (nativeUdp != [] || lib.any (ports: ports != []) (lib.attrValues cfg.udpPorts))) ''
          chain published_udp_snat {
            ${import ./udp.nix {
            inherit lib listeners;
            owners = cfg.udpPorts;
          }}
          }
          chain postrouting {
            type nat hook postrouting priority srcnat - 1; policy accept;
            ${units.uplinkRules "oif" ''iifname { "idrp*", "idr-root" } meta l4proto udp jump published_udp_snat''}
          }
        ''}
        chain forward {
          type filter hook forward priority filter; policy drop;
          ${units.uplinkRules "iif" ''oifname { "idrp*", "idr-root" } ct status dnat accept''}
          ${units.uplinkRules "iif" ''oifname { "idrp*", "idr-root" } ct state established,related accept''}
          ${units.uplinkRules "oif" ''iifname { "idrp*", "idr-root" } ct state established,related accept''}
          ${cfg.extraForwardRules}
          iifname "idr-root" reject
        }
      '';
      systemd.paths.idr-physical-firewall-retry = {
        wantedBy = ["multi-user.target"];
        pathConfig = {
          PathExists = ["/run/idr-physical-firewall/pending" "/run/idr-physical-firewall/draining"];
          TriggerLimitIntervalSec = 0;
        };
      };
      systemd.services.idr-physical-firewall-retry = units.service {
        description = "Finish a pending physical firewall update";
        unitConfig.StartLimitIntervalSec = 0;
        inherit path;
        serviceConfig = {
          Type = "oneshot";
          ExecStartPre = "${pkgs.coreutils}/bin/sleep 10";
          ExecStart = retry;
        };
      };
      systemd.services.idr-physical-firewall = units.service {
        inherit path;
        description = "Physical network firewall";
        wantedBy = ["sysinit.target"];
        unitConfig.DefaultDependencies = false;
        before = ["network-pre.target"];
        reloadIfChanged = true;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStartPre =
            [
              "${config.systemd.package}/lib/systemd/systemd-sysctl --prefix=/net"
              "${pkgs.procps}/bin/sysctl -qw net.ipv4.ip_forward=1"
              "${pkgs.procps}/bin/sysctl -qw net.ipv6.conf.all.${
                if lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.17"
                then "force_forwarding"
                else "forwarding"
              }=1"
            ]
            ++ lib.optional (lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.17")
            "${pkgs.procps}/bin/sysctl -qw net.ipv6.conf.default.force_forwarding=1";
          ExecStart = "${locked} apply";
          ExecReload = "${locked} apply";
          RuntimeDirectoryPreserve = true;
          RuntimeDirectory = "idr-physical-firewall";
        };
      };
    }
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry.sources.network.units = ["idr-physical-firewall.service" "idr-physical-firewall-retry.service" "idr-physical-firewall-retry.path"];
    })
  ]);
}
