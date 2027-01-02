top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.connectivity.lan;
  endpoint = import ./endpoint-type.nix {inherit lib top;};
  physical = config.idr.network.physical.units;
  name = "idr-connectivity-lan";
  key = "lan_discovery_ed25519_key";
  machineFile = config.idr.preset.base.defaultSopsFile or null;
  machineSecrets = lib.optionalAttrs (machineFile != null && lib.hasSuffix ".json" (toString machineFile)) (lib.importJSON machineFile);
  missingKey = "idr.connectivity.lan.advertise on ${config.networking.hostName}: the machine has no discovery key yet. Enter the project's development shell as an operator who can decrypt the machine's secrets, which adds ${key} to them, or set both identity and publicKey.";

  finding = cfg.peers != {};
  enabled = cfg.advertise || finding;
  # An assertion explains what is missing otherwise.
  identified = cfg.advertise && cfg.identity != null && cfg.publicKey != null;
  # The names are served in the physical namespace, through the resolvers of
  # the network module.
  resolving = finding && config.idr.network.enable && config.services.resolved.enable;
  resolver = "127.0.53.61";
  runtime = "/run/${name}";
  measured = config.idr.telemetry.collecting or false;

  secrets = config.idr.secrets;
  # Current and previous secret by what the program calls their credential.
  credentials =
    lib.optionalAttrs identified {
      identity = {
        current = cfg.identity;
        previous = secrets.lan-identity-previous;
      };
    }
    // lib.mapAttrs' (label: _:
      lib.nameValuePair "peer-${label}" {
        current = secrets."lan-peer-current-${label}";
        previous = secrets."lan-peer-previous-${label}";
      })
    cfg.peers;
  followed = lib.concatMap (pair: [pair.current pair.previous]) (lib.attrValues credentials);
  settings = pkgs.writeText "${name}.json" (builtins.toJSON ({
      version = 1;
      inherit (cfg) port;
      uplinks =
        if cfg.interfaces != []
        then {
          group = null;
          names = cfg.interfaces;
        }
        else if physical.enabled
        then {
          group = 4271;
          names = config.idr.network.physical.uplinks;
        }
        else {
          group = null;
          names = [];
        };
      peers = lib.attrNames cfg.peers;
    }
    // lib.optionalAttrs cfg.advertise {inherit (cfg) publicKey;}
    // lib.optionalAttrs measured {metrics = "${runtime}/metrics.prom";}));

  mdnsPort = 5353;
  ports = [mdnsPort] ++ lib.optional cfg.advertise cfg.port;
  onUplinks = rule:
    if cfg.interfaces == []
    then physical.uplinkRules "iif" rule
    else "iifname { ${lib.concatMapStringsSep ", " builtins.toJSON cfg.interfaces} } ${rule}";
in {
  key = toString ./nixos-module.nix;

  imports = [top.self.modules.nixos.network top.self.modules.nixos.secrets];

  options.idr.connectivity.lan = {
    advertise = mkOption {
      type = types.bool;
      default = false;
      description = "Let machines that trust this one find it on the local network.";
    };
    endpoint = mkOption {
      type = types.raw;
      readOnly = true;
      # Always a set, so that a development shell can evaluate machines that
      # trust this one before it has created this one's key.
      default = {
        publicKey =
          if !cfg.advertise
          then throw "idr.connectivity.lan.endpoint of ${config.networking.hostName} needs idr.connectivity.lan.advertise = true on that machine."
          else if cfg.publicKey == null
          then throw missingKey
          else cfg.publicKey;
        inherit (cfg) retainFor;
      };
      defaultText = lib.literalMD "this machine's public key and `retainFor`";
      description = "This machine's identity, for `peers` of the machines that trust it.";
    };
    peers = mkOption {
      type = types.attrsOf endpoint;
      default = {};
      example = lib.literalExpression "{ alpha = top.self.nixosConfigurations.alpha.config.idr.connectivity.lan.endpoint; }";
      description = "Machines to find on the local network, by a label of lowercase letters, digits and hyphens. Programs of this machine reach a machine that proved its identity as `<label>.lan.idr`.";
    };
    retainFor = mkOption {
      type = types.ints.unsigned;
      default = 172800;
      description = "Seconds to accept and prove this machine's previous key after a rotation, measured on each machine from its own deployment.";
    };
    interfaces = mkOption {
      type = types.listOf (types.strMatching "[a-zA-Z0-9_.:-]{1,15}");
      default = [];
      example = ["enp1s0"];
      description = "Interfaces to use. When empty, all uplinks of the machine.";
    };
    port = mkOption {
      type = types.ints.between 1024 65535;
      default = 61053;
      description = "UDP port on which this machine proves its identity, open on the uplinks while it advertises itself. Other machines learn it from the announcement.";
    };
    identity = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default =
        if machineFile != null
        then {
          sopsFile = machineFile;
          inherit key;
        }
        else null;
      defaultText = lib.literalMD "`${key}` in `idr.preset.base.defaultSopsFile`";
      description = "This machine's Ed25519 private key, in PEM. Use it for nothing else.";
    };
    publicKey = mkOption {
      type = types.nullOr types.str;
      default = machineSecrets."${key}_pub_unencrypted" or null;
      defaultText = lib.literalMD "`${key}_pub_unencrypted` in `idr.preset.base.defaultSopsFile`";
      description = "The public key of `identity`, in base64.";
    };
  };

  config = lib.mkIf enabled (lib.mkMerge [
    {
      assertions =
        [
          {
            assertion = cfg.advertise -> identified;
            message = missingKey;
          }
          {
            assertion = cfg.advertise -> cfg.port != mdnsPort;
            message = "idr.connectivity.lan.port: mDNS itself uses port ${toString mdnsPort}.";
          }
        ]
        ++ map (label: {
          assertion = builtins.match "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?" label != null;
          message = "idr.connectivity.lan.peers.${label}: the label becomes a DNS name and takes only lowercase letters, digits and inner hyphens, at most 63.";
        }) (lib.attrNames cfg.peers);

      # The identity can itself name a secret here. Decide the names
      # without evaluating it.
      idr.secrets =
        lib.optionalAttrs (cfg.advertise && cfg.publicKey != null) {
          lan-identity-previous = {
            previousOf =
              if cfg.identity == null
              then throw missingKey
              else cfg.identity;
            inherit (cfg) retainFor;
            group = "root";
          };
        }
        # Public keys, kept as secrets for the retention of previous values.
        // lib.concatMapAttrs (label: peer: {
          "lan-peer-current-${label}" = {
            exec = "printf %s ${lib.escapeShellArg peer.publicKey}";
            group = "root";
          };
          "lan-peer-previous-${label}" = {
            previousOf = secrets."lan-peer-current-${label}";
            inherit (peer) retainFor;
            group = "root";
          };
        })
        cfg.peers;
      idr.secrets-used = followed;
      idr.secrets-restarts =
        map (secret: {
          target = secret.restartTarget;
          service = name;
        })
        followed;

      systemd.services.${name} = physical.service {
        description = "Find trusted machines on the local network";
        wantedBy = ["multi-user.target"];
        wants = map (secret: secret.restartTarget) followed;
        after = map (secret: secret.restartTarget) followed ++ lib.optional resolving "${name}.socket";
        requires = lib.optional resolving "${name}.socket";
        # Keeps the addresses that it found over a restart.
        stopIfChanged = false;
        notSocketActivated = true;
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig = top.idr-lib.hardening.network {
          # The connectivity service binds our runtime directory on start.
          Type = "exec";
          ExecStart = "${lib.getExe (pkgs.callPackage ./discovery {})} ${settings}";
          LoadCredential = lib.concatLists (lib.mapAttrsToList (credential: pair: [
              "current-${credential}:${pair.current.path}"
              "previous-${credential}:${pair.previous.path}"
            ])
            credentials);
          ImportCredential = ["idr.workspace-id"];
          RuntimeDirectory = name;
          RuntimeDirectoryMode = "0755";
          RuntimeDirectoryPreserve = true;
          RestartKillSignal = "SIGUSR2";
          Restart = "always";
          RestartSec = 1;
        };
      };
    }
    (lib.mkIf physical.enabled {
      idr.network.physical = {
        extraInputRules = lib.concatStringsSep "\n" (
          [
            (onUplinks "ip daddr 224.0.0.251 udp dport ${toString mdnsPort} accept")
            (onUplinks "ip6 daddr ff02::fb udp dport ${toString mdnsPort} accept")
          ]
          ++ lib.optional cfg.advertise (onUplinks "udp dport ${toString cfg.port} accept")
        );
        reservedPorts =
          map (port: {
            proto = "udp";
            inherit port;
          })
          ports;
      };
    })
    (lib.mkIf (!physical.enabled) {
      networking.firewall =
        if cfg.interfaces == []
        then {allowedUDPPorts = ports;}
        else {interfaces = lib.genAttrs cfg.interfaces (_: {allowedUDPPorts = ports;});};
    })
    (lib.mkIf resolving {
      systemd.sockets.${name} = physical.socket {
        description = "Names of trusted machines on the local network";
        wantedBy = ["sockets.target"];
        socketConfig.ListenDatagram = "${resolver}:53";
      };
      idr.network.namespaces = lib.genAttrs (["root"] ++ lib.optional physical.enabled "physical") (_: {
        dns.zones."lan.idr" = {
          nameservers = [resolver];
          upstream = "physical";
        };
      });
    })
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry.sources.${name} = {
        units = ["${name}.service"] ++ lib.optional resolving "${name}.socket";
        metrics.discovery = {
          format = "prometheus";
          file = "${runtime}/metrics.prom";
        };
        alerts.${name}.rules = import ./telemetry.nix {inherit lib;};
      };
    })
  ]);
}
