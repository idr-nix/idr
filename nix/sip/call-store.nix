# One durable Valkey instance per recoverable SIP gateway.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.sip.callStore;
  storage = "idr-sip-store-${config.idr.mesh.id}";
  init = pkgs.writeShellScript "sip-initialize-call-store" ''
    set -eu
    cli() { ${lib.getExe' pkgs.valkey "redis-cli"} -h ::1 -p ${toString cfg.port} -t 2 --raw "$@"; }
    for attempt in {1..120}; do
      if [ "$(cli PING)" = PONG ]; then
        cli SET idr-sip:gateway ${cfg.gatewayId} NX >/dev/null
        if [ "$(cli GET idr-sip:gateway)" = ${cfg.gatewayId} ]; then exit 0; fi
        echo "SIP call store contains data for a different gateway" >&2
        exit 1
      fi
      ${pkgs.coreutils}/bin/sleep 0.25
    done
    exit 1
  '';
in {
  _class = "service";
  imports = [
    top.self.modules.service.mesh
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${storage}";};})
  ];
  options.idr.sip.callStore = {
    gatewayId = mkOption {
      type = types.strMatching "[0-9a-f]{12}";
      description = "SIP gateway whose dialogs and media sessions this store serves.";
    };
    gatewayAddress = mkOption {
      type = types.str;
      internal = true;
      description = "Fixed mesh IPv6 address of the elected writer.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 6379;
      description = "Valkey TCP port in the store namespace.";
    };
  };
  config = {
    idr.mesh.peers.${cfg.gatewayId}.inbound.valkey = {
      proto = "tcp";
      inherit (cfg) port;
    };
    # Only the elected gateway may write to these databases, including on
    # established connections. Other instances of its mesh ID have their
    # own authenticated WireGuard addresses.
    idr.network.nftables.tables.sip_call_store.content = ''
      chain input {
        type filter hook input priority filter - 10; policy accept;
        iifname "lo" return
        iifname "idr-mesh" ip6 saddr ${cfg.gatewayAddress} return
        tcp dport ${toString cfg.port} drop
      }
    '';
    configData."call-store.conf".text = ''
      bind ::
      protected-mode no
      port ${toString cfg.port}
      dir /var/lib/${storage}
      save ""
      appendonly yes
      appendfsync always
      maxmemory-policy noeviction
      notify-keyspace-events KEA
    '';
    process.argv = [(lib.getExe' pkgs.valkey "redis-server") config.configData."call-store.conf".path];
    systemd.service.serviceConfig = {
      DynamicUser = true;
      StateDirectory = storage;
      StateDirectoryMode = "0700";
      ExecStartPost = init;
      Restart = "on-failure";
      RestrictAddressFamilies = ["AF_INET6" "AF_INET" "AF_UNIX"];
    };
  };
}
