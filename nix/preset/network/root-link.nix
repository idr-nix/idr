{rootGateway4}: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  physical = config.idr.network.physical;
  cfg = physical.rootLink;
  units = import ./units.nix {inherit config lib;};
  inherit (import ./ports.nix {inherit lib;}) portText;
  root4 = "10.202.0.1";
  root6 = "fd1d:7068:7973::2";
  phy6 = "fd1d:7068:7973::1";

  published = cfg.publish;
  families = {
    "ip" = root4;
    ip6 = root6;
  };
  rootDnat = lib.concatMapStrings (entry:
    lib.concatStrings (lib.mapAttrsToList (family: addr: let
      sources = lib.filter (s: (lib.hasInfix ":" s) == (family == "ip6")) entry.sources;
      restrict = lib.optionalString (sources != []) "${family} saddr { ${lib.concatStringsSep ", " sources} } ";
    in
      lib.optionalString (entry.sources == [] || sources != []) (units.uplinkRules "iif"
        "fib daddr type local meta nfproto ${
          if family == "ip"
          then "ipv4"
          else "ipv6"
        } ${restrict}${entry.proto} dport ${portText entry.port} dnat ${family} to ${addr}"
        + "\n"))
    families))
  published;
  internet = cfg.internet.enable;
  rootLink = pkgs.writers.writeNu "idr-root-link" (builtins.readFile ./root-link.nu);
  settings = pkgs.writeText "idr-root-link.json" (builtins.toJSON {
    inherit internet;
    udp = lib.any (entry: entry.proto == "udp") published;
    namespace = units.path;
    routes = [
      {
        family = "-4";
        address = root4;
        gateway = rootGateway4;
        prefix = 31;
      }
      {
        family = "-6";
        address = root6;
        gateway = phy6;
        prefix = 126;
      }
    ];
  });
  inRoot = "^${pkgs.util-linux}/bin/nsenter --target 1 --net --mount -- ${rootLink}";
  resolvectl = "${config.systemd.package}/bin/resolvectl";
in {
  options.idr.network.physical.rootLink = {
    enable = lib.mkEnableOption "a veth between root and physical for host services";
    internet.enable = lib.mkEnableOption "internet access through physical for services in root";
    inherit (import ./ports.nix {inherit lib;}) publish;
  };
  config = lib.mkMerge [
    (lib.mkIf physical.enable {
      # Physical applies source/port policy at DNAT. Keep the receive path
      # stable during handoffs. Match only the IDR veth and its address.
      networking.firewall = {
        extraInputRules = lib.mkIf config.networking.nftables.enable ''
          iifname "idr-physical" iifgroup 4271 ip daddr ${root4} meta l4proto { tcp, udp } accept
          iifname "idr-physical" iifgroup 4271 ip6 daddr ${root6} meta l4proto { tcp, udp } accept
        '';
        extraCommands = lib.mkIf (!config.networking.nftables.enable) (lib.concatMapStringsSep "\n" (proto: ''
          iptables -A nixos-fw -i idr-physical -m devgroup --src-group 4271 -d ${root4} -p ${proto} -j nixos-fw-accept
          ip6tables -A nixos-fw -i idr-physical -m devgroup --src-group 4271 -d ${root6} -p ${proto} -j nixos-fw-accept
        '') ["tcp" "udp"]);
      };
      idr.network.physical.retireRootLink = lib.mkIf (!cfg.enable) ''
        if ("root-link" | path exists) {
          ${inRoot} down ${settings}
          rm --force root-link
        }
      '';
    })
    (lib.mkIf (physical.enable && cfg.enable) {
      # The root veth owns its policy rules. networkd must keep them when it
      # restarts during the live handoff or configures another root interface.
      systemd.network.config.networkConfig.ManageForeignRoutingPolicyRules = lib.mkDefault false;
      idr.network.physical = {
        prepareRootLink = ''
          ${inRoot} up ${settings}
        '';
        publishedPorts = cfg.publish;
        udpPorts = lib.genAttrs [root4 root6] (_: map (e: e.port) (lib.filter (e: e.proto == "udp") cfg.publish));
        extraInputRules = lib.mkIf (internet && config.services.resolved.enable) ''
          iifname "idr-root" ip daddr ${rootGateway4} meta l4proto { tcp, udp } th dport 53 accept
        '';
        extraForwardRules = lib.mkIf internet ''
          ${units.uplinkRules "oif" ''iifname "idr-root" ip saddr ${root4} accept''}
          ${units.uplinkRules "oif" ''iifname "idr-root" ip6 saddr ${root6} accept''}
        '';
        tables.idr_root_link = ''
          chain prerouting {
            type nat hook prerouting priority dstnat; policy accept;
            ${rootDnat}
          }
          chain postrouting {
            type nat hook postrouting priority srcnat; policy accept;
            ${lib.optionalString internet (units.uplinkRules "oif" ''iifname "idr-root" masquerade'')}
          }
        '';
      };
      assertions = [
        {
          assertion = lib.all (entry:
            (lib.isInt entry.port || entry.port.from <= entry.port.to)
            && lib.all (source: builtins.match "[0-9a-fA-F.:/]+" source != null) entry.sources)
          cfg.publish;
          message = "Root link published ports need ordered ranges and IP addresses or CIDR sources.";
        }
      ];
      systemd.services.idr-physical-root-dns = lib.mkIf config.services.resolved.enable {
        wantedBy = ["multi-user.target" "systemd-resolved.service"];
        after = ["systemd-resolved.service" "idr-physical-firewall.service"];
        requires = ["idr-physical-firewall.service"];
        partOf = ["systemd-resolved.service" "idr-physical-firewall.service"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart =
            if cfg.internet.enable
            then ["${resolvectl} dns idr-physical ${rootGateway4}" "${resolvectl} domain idr-physical ~."]
            else "${resolvectl} revert idr-physical";
        };
      };
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf (physical.enable && cfg.enable && config.services.resolved.enable) {
      idr.telemetry.sources.network.units = ["idr-physical-root-dns.service"];
    }))
  ];
}
