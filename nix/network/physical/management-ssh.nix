# Management SSH with a physical namespace: physical forwards its ports to
# OpenSSH in root, or a socket in physical starts OpenSSH for each connection.
top: {
  config,
  lib,
  options,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.network.physical.ssh;
  openssh = config.services.openssh;
  fail2ban = config.services.fail2ban;
  units = import ./units.nix {inherit config lib;};
  # Explicit addresses and input rules (including the Fail2ban SSH jail)
  # belong to physical. Forwarded traffic never reaches its input hook.
  routable =
    units.separateHosts
    && config.networking.nftables.enable
    && openssh.openFirewall
    && openssh.listenAddresses == []
    && openssh.ports != []
    && !(fail2ban.enable && (fail2ban.jails.sshd.enabled or true));
  entries =
    map (port: {
      inherit port;
      proto = "tcp";
    })
    cfg.ports;
in {
  options.idr.network.physical.ssh = {
    sources = mkOption {
      type = types.listOf (types.addCheck types.str top.idr-lib.ip.isNetwork);
      default = top.idr-lib.allNetworks;
      example = ["192.0.2.0/24" "2001:db8:1::/64"];
      apply = sources:
        assert lib.assertMsg (sources != [])
        "Set idr.network.physical.ssh.sources to at least one address or network. To manage SSH firewall rules yourself, set services.openssh.openFirewall = false.";
          lib.unique sources;
      description = "Client addresses or networks allowed to reach management SSH through the physical namespace when `services.openssh.openFirewall` is enabled.";
    };
    ports = mkOption {
      type = types.listOf types.port;
      internal = true;
      readOnly = true;
      description = "Ports on which OpenSSH listens.";
      default = lib.unique (
        if openssh.listenAddresses == []
        then openssh.ports
        else
          lib.concatMap (a:
            if a.port == null
            then openssh.ports
            else [a.port])
          openssh.listenAddresses
      );
    };
    routed = mkOption {
      type = types.bool;
      internal = true;
      readOnly = true;
      description = "Whether physical forwards the SSH ports to OpenSSH in root.";
      default = openssh.enable && routable && !openssh.startWhenNeeded;
    };
  };

  config = lib.mkMerge [
    {
      idr.network.physical.reservedPorts = lib.mkIf (openssh.enable && !cfg.routed) entries;
    }
    (lib.mkIf units.enabled {
      systemd.services.fail2ban = lib.mkIf fail2ban.enable (units.service {});
      services.openssh.startWhenNeeded = lib.mkIf (openssh.enable && !routable) true;
      systemd.sockets.sshd = lib.mkIf (openssh.enable && openssh.startWhenNeeded) (units.socket {
        socketConfig = {
          FreeBind = true;
          # Per-connection sshd processes cannot enforce listener-wide limits.
          MaxConnectionsPerSource = lib.mkDefault 10;
        };
      });
    })
    (lib.optionalAttrs (options ? idr.network.namespaces) (lib.mkIf cfg.routed {
      services.openssh.settings.PerSourceMaxStartups = lib.mkDefault 10;
      idr.network.namespaces.root.links.physical.publish = lib.listToAttrs (map (entry:
        lib.nameValuePair "openssh-${toString entry.port}" (entry
          // {
            early = true;
            sources = lib.mkDefault cfg.sources;
          }))
      entries);
      # NixOS opens the configured ports on every host interface. Guard
      # excluded interfaces even before the namespace manager starts. It
      # marks what a local link grants.
      networking.nftables.tables.idr_ssh = {
        family = "inet";
        content = ''
          chain input {
            type filter hook input priority filter - 1; policy accept;
            iifgroup 4272 meta mark 0x494452 accept
            iifname != { "lo", "idr-physical" } ct state new tcp dport { ${lib.concatMapStringsSep ", " toString cfg.ports} } drop
          }
        '';
      };
    }))
    (lib.optionalAttrs (options ? idr.telemetry) (let
      journals =
        lib.optionals openssh.enable ["sshd.service" "sshd.socket" "sshd@.service" "sshd-keygen.service"]
        ++ lib.optional fail2ban.enable "fail2ban.service";
    in {
      idr.telemetry.sources.ssh = lib.mkIf (journals != []) {units = journals;};
    }))
  ];
}
