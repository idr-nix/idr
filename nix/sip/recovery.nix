# Restore a single active SIP gateway from a dedicated store on another machine.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  gateway = config.idr.sip.gateway;
  recovery = gateway.recovery;
  gatewayId = config.idr.mesh.id;
  unit = baseNameOf (dirOf config.configData."gateway.json".path);
  store = recovery.store;
  storeModule = {
    imports = [(lib.modules.importApply ./call-store.nix top)];
    idr.mesh.id = store.id;
    idr.sip.callStore = {
      inherit gatewayId;
      gatewayAddress = config.idr.mesh.singleton.address;
      inherit (store) port;
    };
    idr.mesh.peers.${gatewayId}.psk = lib.mkIf (store.psk ? source) (lib.mkDefault (top.idr-lib.secretSourceOf store.psk));
  };
  # The supervisor, Kamailio and rtpengine's Pub/Sub clients use the same
  # loopback Valkey endpoint.
  # Pin the proxy to one instance of the store. Never distribute connections
  # across independent databases that happen to share a mesh ID.
  proxy = pkgs.writeShellScript "sip-call-store-proxy" ''
    set -euo pipefail
    peer=/run/idr-mesh/peers/${store.id}.json
    peer_address() {
      ${lib.getExe pkgs.jq} -er '
        select(.version == 1 and (.instances | length) == 1)
        | .instances[0].address | select(test("^[0-9a-fA-F:]+$"))' "$peer"
    }
    address=$(peer_address) || {
      echo "Expected one registered mesh instance of the SIP call store" >&2
      exit 1
    }
    remote() {
      ${pkgs.coreutils}/bin/timeout 5 ${lib.getExe' gateway.packages.valkey "redis-cli"} -h "$address" -p ${toString store.port} -e --raw "$@"
    }
    owner=$(remote GET idr-sip:gateway)
    if [ "$owner" != "${gatewayId}" ]; then
      echo "The registered Valkey has not identified itself as this gateway's call store" >&2
      exit 1
    fi
    # The lease has fenced the old machine's network. Close its surviving
    # TCP connections before reading call state: buffered writes on a half
    # open connection must never arrive after the standby's restore. Match
    # the address as Valkey sees it, and leave store-local clients alone.
    disconnect=$(printf 'CLIENT ID\nCLIENT LIST\n' | remote | ${lib.getExe pkgs.gawk} '
      NR == 1 { me = $0; next }
      {
        id = address = ""
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^id=[0-9]+$/) id = substr($i, 4)
          if ($i ~ /^addr=/) address = substr($i, 6)
        }
        if (id != "" && sub(/:[0-9]+$/, "", address)) peers[id] = address
      }
      END {
        if (!(me in peers)) exit 1
        for (id in peers)
          if (id != me && peers[id] == peers[me]) print "CLIENT KILL ID", id
      }')
    if [ -n "$disconnect" ]; then remote <<< "$disconnect" >/dev/null; fi
    ${lib.getExe pkgs.socat} TCP4-LISTEN:6379,bind=127.0.0.1,reuseaddr,fork "TCP6:[$address]:${toString store.port},connect-timeout=2" &
    proxy=$!
    while kill -0 "$proxy" && [ "$(peer_address)" = "$address" ]; do
      ${pkgs.coreutils}/bin/sleep 2
    done
    # systemd closes the proxy and all existing connections before the next
    # start selects and checks the new endpoint.
    exit 1
  '';
  # The supplied store module owns this ID. A wrong endpoint or a store of
  # a different gateway must fail before any process can clear a media database.
  checkStore = pkgs.writeShellScript "sip-check-call-store" ''
    set -eu
    for attempt in {1..30}; do
      owner=$(${lib.getExe' gateway.packages.valkey "redis-cli"} -h 127.0.0.1 -p 6379 -t 2 --raw GET idr-sip:gateway) || owner=
      if [ "$owner" = "${gatewayId}" ]; then exit 0; fi
      if [ -n "$owner" ]; then
        echo "The connected store belongs to a different SIP gateway" >&2
        exit 1
      fi
      ${pkgs.coreutils}/bin/sleep 0.25
    done
    echo "The SIP call store has not answered for this gateway" >&2
    exit 1
  '';
  mediaReady = pkgs.writeShellScript "sip-wait-restored-media" ''
    set -eu
    until test -s "$RUNTIME_DIRECTORY/current.json"; do
      ${pkgs.coreutils}/bin/sleep 0.1
    done
  '';
in {
  _class = "service";
  imports = [
    (top.idr-lib.blockSecretRotation "The SIP gateway on ${unit} must drain calls before changing its recovery key."
      (lib.optional (recovery != null) recovery.key))
  ];
  options.idr.sip.gateway.recovery = mkOption {
    default = null;
    type = types.nullOr (types.submodule {
      options = {
        key = mkOption {
          type = top.idr-lib.types.secret;
          description = "Shared random secret of at least 32 bytes. Every candidate derives the same topology, Digest nonce and registration keys from it.";
        };
        store = {
          id = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            description = "Mesh ID of the persistent Valkey instance dedicated to this SIP gateway.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "Mesh peer key for the call store. A secret source can be shared with its machine.";
          };
          port = mkOption {
            type = types.ints.between 1 65535;
            default = 6379;
            description = "TCP port of the call store on the mesh.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Import into a service on an independent machine to run the dedicated persistent Valkey for this gateway.";
          };
        };
      };
      config.store.module = storeModule;
    });
    description = "Keep the call state of a single active gateway in a dedicated mesh Valkey so a second machine can take over established UDP SIP and RTP calls.";
  };

  config = lib.mkIf (recovery != null) {
    assertions = [
      {
        assertion = store.id != gatewayId;
        message = "The SIP recovery store must have its own mesh ID.";
      }
    ];
    idr.mesh = {
      peers.${store.id}.psk = store.psk;
      singleton = {
        enable = true;
        readyFile = lib.mkDefault "/run/idr-sip-${unit}/ready";
        readyMaxAgeSeconds = lib.mkDefault 15;
        units = ["${unit}-switch"] ++ lib.optional (gateway.captures.enable && gateway.captures.media) "${unit}-capture";
      };
    };
    systemd.services.valkey = {
      description = "Connection to the shared SIP call store";
      serviceConfig = {
        DynamicUser = true;
        ExecStart = proxy;
        ExecStartPost = checkStore;
        TimeoutStartSec = 90;
        Restart = "always";
        RestartSec = 1;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
      };
    };
    # Starting the launcher is asynchronous. Hold the gateway's existing After
    # dependency until rtpengine has restored the owner's media database.
    systemd.services.rtpengine.serviceConfig = {
      ExecStartPost = mediaReady;
      TimeoutStartSec = 120;
    };
    systemd.service.serviceConfig.ExecStartPre = [
      checkStore
      "${pkgs.coreutils}/bin/test -s /run/idr-sip-${unit}-rtpengine/current.json"
    ];
  };
}
