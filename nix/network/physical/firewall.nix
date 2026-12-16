top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  cfg = config.idr.network.physical;
  units = import ./units.nix {inherit config lib;};
  ssh = config.services.openssh;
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
  firewall = pkgs.writers.writeNu "idr-physical-firewall" ''
    source ${./firewall.nu}

    def "main apply" [] {
      cd /run/idr-physical-firewall
      touch pending
      commit-tables ${tables}
      rm --force pending
    }

    def "main retry" [] {
      if ("/run/idr-physical-firewall/pending" | path exists) { print reload }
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
  path = [pkgs.coreutils pkgs.nftables pkgs.util-linux];
in {
  options.idr.network.physical = {
    reservedPorts = lib.mkOption {
      internal = true;
      type = lib.types.listOf (lib.types.submodule {
        options = {
          proto = lib.mkOption {
            type = top.idr-lib.types.transportProtocol;
            description = "Transport protocol of the reserved port.";
          };
          port = lib.mkOption {
            type = top.idr-lib.types.portOrRange;
            description = "Reserved port or inclusive range.";
          };
          sources = lib.mkOption {
            type = lib.types.listOf lib.types.nonEmptyStr;
            default = [];
            description = "Source addresses or networks, or an empty list for all sources.";
          };
        };
      });
      default = [];
    };
    extraForwardRules = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Additional nftables forwarding rules between interfaces in the physical namespace.";
    };
    extraInputRules = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Additional nftables input rules in the physical namespace.";
    };
    tables = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = {};
      internal = true;
    };
  };
  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      idr.network.physical.tables.idr_physical = ''
        chain input {
          type filter hook input priority filter; policy drop;
          iifname "lo" accept
          iifgroup 4272 meta mark 0x494452 accept
          ct state established,related accept
          meta l4proto 58 accept comment "ICMPv6"
          ip protocol icmp accept
          ${units.uplinkRules "iif" "udp sport 67 udp dport 68 accept"}
          ${units.uplinkRules "iif" "udp sport 547 udp dport 546 accept"}
          ${lib.optionalString (ssh.enable && ssh.startWhenNeeded && ssh.openFirewall && cfg.ssh.ports != []) (units.uplinkRules "iif" "tcp dport { ${lib.concatMapStringsSep ", " toString cfg.ssh.ports} } accept")}
          ${cfg.extraInputRules}
        }
        # Only a packet admitted by the network daemon's earlier chains
        # carries the authorization mark for an IDR veth.
        chain forward {
          type filter hook forward priority filter; policy drop;
          iifgroup 4272 meta mark 0x494452 accept
          oifgroup 4272 meta mark 0x494452 accept
          ${cfg.extraForwardRules}
        }
      '';
      systemd.paths.idr-physical-firewall-retry = {
        wantedBy = ["multi-user.target"];
        pathConfig = {
          PathExists = ["/run/idr-physical-firewall/pending"];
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
