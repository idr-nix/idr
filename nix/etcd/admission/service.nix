# The options of a host member for its clients. machine.nix serves them.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.etcd;
  network = cfg.clientNetwork;
  identity = import ./identity.nix top;
  secret = top.idr-lib.types.secret;
  label = types.strMatching "[A-Za-z0-9_.-]+";
in {
  _class = "service";
  key = toString ./service.nix;

  options.idr.etcd = {
    clients = mkOption {
      default = {};
      description = "Groups of clients that reach this host member over WireGuard. Every replica of a client uses its group's settings and registers a key of its own.";
      type = types.attrsOf (types.submodule ({
        name,
        config,
        ...
      }: {
        imports = [./psk.nix];
        options = {
          psk = mkOption {
            type = secret;
            description = "The group's preshared key, for example from `wg genpsk`. Clients register with it. etcd still asks for their credentials.";
          };
          maxRegistrations = mkOption {
            type = types.ints.positive;
            default = 64;
            description = "How many replicas can be registered at a time. A replica that restarts its machine registers anew and counts twice until idleSeconds have passed.";
          };
          confirmSeconds = mkOption {
            type = top.idr-lib.types.atLeast 10;
            default = 30;
            description = "Seconds that a new registration has for its first WireGuard handshake.";
          };
          idleSeconds = mkOption {
            type = top.idr-lib.types.atLeast 200;
            default = 600;
            description = "Seconds without a handshake or a renewed registration after which a replica is removed. It registers again when it returns.";
          };
          endpoint = mkOption {
            type = types.raw;
            readOnly = true;
            description = "What a client of this group takes as `idr.etcd.proxy.endpoints.<member>`, with the source of the preshared key.";
          };
        };
        config.endpoint.host = {
          inherit (cfg) cluster clientPort;
          member = cfg.name;
          group = name;
          serverAddress = network.address;
          inherit (network) publicKey wireguardPort registrationPort addresses lan workspaceAddress port;
          psk = top.idr-lib.secretSourceOf config.psk;
          inherit (config) previousPskSeconds;
        };
      }));
    };
    clientNetwork = {
      privateKey = mkOption {
        type = secret;
        description = "WireGuard private key of this member for its clients.";
      };
      publicKey = mkOption {
        type = types.strMatching "[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=";
        default = network.privateKey.publicKey or (throw "Set idr.etcd.clientNetwork.publicKey when privateKey is not a generated WireGuard key.");
        defaultText = lib.literalMD "the public part of the generated `privateKey`";
        description = "Public key of privateKey. The clients trust only this one, and the member refuses to serve with another.";
      };
      address = mkOption {
        type = types.str;
        readOnly = true;
        default = identity.address cfg.cluster cfg.name;
        defaultText = lib.literalMD "derived from the cluster and member names";
        description = "IPv6 address inside WireGuard at which clients reach etcd.";
      };
      wireguardPort = mkOption {
        type = types.port;
        default = 61011;
        description = "UDP port for the clients' WireGuard traffic. Members that share a machine need distinct ones.";
      };
      registrationPort = mkOption {
        type = types.port;
        default = 61012;
        description = "UDP port on which clients register. Members that share a machine need distinct ones.";
      };
      addresses = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["203.0.113.4" "2001:db8::4"];
        description = "Addresses at which clients reach this machine.";
      };
      lan = mkOption {
        type = types.nullOr types.raw;
        default = null;
        description = "Endpoint that idr.connectivity exports for clients on the machine's own LAN.";
      };
      workspaceAddress = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Address that idr.connectivity exports for clients that run beside this machine as local or lab VMs.";
      };
      port = mkOption {
        type = types.port;
        default = 61009;
        description = "UDP port of idr.connectivity on this machine.";
      };
    };
  };

  config = lib.mkIf (cfg.clients != {}) {
    idr.secrets-used = [network.privateKey] ++ map (group: group.psk) (lib.attrValues cfg.clients);
    assertions = [
      {
        assertion = lib.all label.check (lib.attrNames cfg.clients);
        message = "etcd ${cfg.cluster}@${cfg.name}: client group names contain only letters, digits, '_', '.' and '-'.";
      }
      {
        assertion = cfg.mode == "host";
        message = "Dynamic etcd client registration belongs to host members.";
      }
    ];
  };
}
