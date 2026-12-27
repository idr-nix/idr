top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.mesh;
  defaultNamePath = "/var/lib/idr-mesh-names/${config.systemd.unitName}.json";
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  declarationPackage = pkgs.callPackage ./declaration {};
  serviceIdPattern = "[0-9a-f]{12}";
  sharedName = types.strMatching "[a-z0-9][a-z0-9-]{0,62}";
  names = lib.concatMap (peer: peer.names) (lib.attrValues cfg.peers);
  inherit (top.idr-lib.types) portOrRange transportProtocol;
  workload = import ./workload.nix;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    ./rolling-options.nix
    (lib.modules.importApply ./readiness/workload.nix top)
  ];

  options.idr.mesh = {
    enable = mkOption {
      type = types.bool;
      default = options.idr.mesh.id.isDefined;
      defaultText = lib.literalMD "Enabled when `idr.mesh.id` is set.";
      description = "Run the service as a mesh workload.";
    };
    srv = mkOption {
      type = types.attrsOf (types.attrsOf types.port);
      default = {};
      example = {"333333333333"."_orders._tcp.seed" = 8080;};
      description = "SRV records by peer ID and owner relative to its mesh domain, pointing to ready named instances at the given port.";
    };
    healthChecks = import ./readiness/options.nix lib;
    startupCheck = mkOption {
      type = types.nullOr (types.addCheck (types.listOf (types.coercedTo types.path toString types.str)) (args: args != [] && builtins.head args != ""));
      default = null;
      description = ''
        Command and arguments to confirm local initialization for systemd.
        The monitor retries until the command exits successfully and then
        sends READY=1 once. Use this for programs that cannot notify systemd
        themselves. The health checks still decide when to send traffic.
      '';
    };

    healthChecked = mkOption {
      type = types.bool;
      readOnly = true;
      default = cfg.healthChecks != {} || cfg.rolling.enable || cfg.startupCheck != null;
      defaultText = lib.literalExpression "config.idr.mesh.healthChecks != {} || config.idr.mesh.rolling.enable || config.idr.mesh.startupCheck != null";
      description = "Whether readiness needs a probe report in addition to the running systemd unit.";
    };

    id = mkOption {
      type = types.strMatching serviceIdPattern;
      example = "222222222222";
      description = "48-bit service ID as twelve lowercase hexadecimal digits. Replicas share this ID.";
    };

    instanceName = mkOption {
      type = types.nullOr (types.either (types.strMatching "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?") (types.submodule {
        options.generate = mkOption {
          type = types.enum [true];
          description = "Generate a unique name on first start and keep it across restarts.";
        };
        options.path = mkOption {
          type = types.nullOr types.externalPath;
          default = null;
          apply = path: let
            dataDir = config.idr.dataDirs.default.path or null;
          in
            if path != null
            then toString path
            else if dataDir != null
            then "${dataDir}/instance-name.json"
            else defaultNamePath;
          description = "File for the generated name in an existing private directory owned by root. Defaults to instance-name.json in idr.dataDirs.default.path or a file under /var/lib/idr-mesh-names.";
        };
      }));
      default = null;
      example = {generate = true;};
      description = ''
        Host label of this instance, unique within its service. Peers read
        it with its current address in `/run/idr-mesh/peers/<id>.hosts`
        even before it is ready. An instance waits for a name in use.
      '';
    };

    instanceStatePrefix = mkOption {
      internal = true;
      readOnly = true;
      type = types.str;
      default = cfg.instanceName.path or defaultNamePath;
      description = ''
        Prefix for persistent files tied to this instance. For a generated
        name this is the name file. Fixed names reserve the default prefix
        without creating a name file.
      '';
    };

    initialInstance = mkOption {
      type = types.nullOr sharedName;
      default = null;
      description = "Shared value in which to record the first registered instance's name. It outlives registrations, so a cluster can tell its first start from an outage.";
    };

    aliases = mkOption {
      type = types.nullOr sharedName;
      default = null;
      example = "places";
      description = ''
        Shared value whose `aliases` object gives instances of this service
        further host labels, each with the instance name that it stands for.
        The service's instances resolve `<label>.<id>.mesh` and read the
        label in `/run/idr-mesh/peers/<id>.hosts`, as they do the name
        itself. A label that is also an instance name is left out.
      '';
    };

    dnsFallback = mkOption {
      type = types.nullOr (types.submodule {
        options.value = mkOption {
          type = sharedName;
          description = "Shared value of this service that lists the instance names.";
        };
        options.field = mkOption {
          type = types.nonEmptyStr;
          description = "Field of the value containing the list of instance names.";
        };
      });
      default = null;
      description = ''
        For TCP clients that need every member's name to resolve at startup.
        When a listed name has no address, this workload's DNS alone answers
        with `ff00::`, which TCP cannot reach. The service name, SRV records
        and peer files still list only actual members.
      '';
    };

    etcd = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "other";
      description = "The machine's `idr.mesh.etcd` cluster that this service registers in; `idr.mesh.defaultEtcd` when null.";
    };

    cluster = mkOption {
      type = types.nullOr types.str;
      readOnly = true;
      description = "The machine's `idr.mesh.etcd` cluster that this service registers in, which its machine sets: `etcd`, or `idr.mesh.defaultEtcd` when that is null.";
    };

    ipv6Prefix = mkOption {
      type = types.nullOr types.str;
      readOnly = true;
      description = "IPv6 /48 prefix of the cluster that this service registers in, which its machine sets. The service's instances have addresses in `<ipv6Prefix>:<id>::/96`.";
    };

    peers = mkOption {
      type = types.attrsOf (types.submodule (peer @ {name, ...}: {
        options.dependency = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Whether this service depends on this peer for normal operation.

            If no member of the peer's cluster is visible before a deployment,
            or any member is unregistered or unready, the deployment requests
            the start or restart of this service's main unit without waiting
            for startup or health checks.

            The service handles the unavailable peer itself. Rolling restart
            limits and mesh readiness still apply. A directly published port
            or another unit ordered after this one can still hold up the switch.
          '';
        };
        options.etcd = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "other";
          description = "The machine's `idr.mesh.etcd` cluster that the peer service registers in; this service's when null. A peer in another cluster runs on the same machine, which links the two services directly.";
        };
        options.link = mkOption {
          type = types.bool;
          default = false;
          description = "Whether this workload reaches only the peer's instance on this machine, over a link, rather than its instances over WireGuard; always so for a peer in another cluster. That instance must be the only one of its service on the machine and declare this service as linked too.";
        };
        options.routes = mkOption {
          type = types.listOf (types.strMatching serviceIdPattern);
          default = [];
          example = ["444444444444"];
          description = "For a peer in another cluster: services that this service or the peer reaches through the other. Each must be a peer of the one that forwards, in its own cluster, and sees the connections as coming from it. List the same services on both.";
        };
        options.psk = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = "WireGuard preshared key shared by this pair of services, a secret of `idr.secrets` or one written here as a source. Required for a peer in this service's cluster that is not linked.";
        };
        options.names = mkOption {
          type = types.listOf (types.strMatching "(\\*\\.)?([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?");
          default = [];
          example = ["vault.example.com" "*.example.com"];
          description = "Domain names that this workload resolves to the peer service's instances. A leading `*.` covers the names below a domain that no other name matches.";
        };
        options.maxInstances = mkOption {
          type = types.ints.positive;
          default = 4096;
          description = "Most instances of the peer service that this workload uses; beyond them, it keeps those whose registrations changed least recently.";
        };
        options.shared = mkOption {
          type = types.listOf sharedName;
          default = [];
          example = ["greeting"];
          description = "For a peer in this service's cluster that is not linked: names from the peer's `idr.mesh.shared` that this workload reads, as `/run/idr-mesh/shared/<peer id>/<name>.json`.";
        };
        options.trust = mkOption {
          type = types.listOf sharedName;
          default = [];
          example = ["ca"];
          description = "For a peer in this service's cluster that is not linked: names from the peer's `idr.mesh.shared`. This workload trusts the PEM certificates in each value's `certificates` list, in addition to the system's: they are added to its `/etc/ssl/certs`, without a restart.";
        };
        options.inbound = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              enable = mkOption {
                type = types.bool;
                default = true;
                description = "Allow connections from this peer on this port or range.";
              };
              proto = mkOption {
                type = transportProtocol;
                description = "Transport protocol of the connections.";
              };
              port = mkOption {
                type = portOrRange;
                example = {
                  from = 50000;
                  to = 60000;
                };
                description = "Port, or range of ports, of this workload that the peer's instances may connect to.";
              };
            };
          });
          default = {};
          example.postgresql = {
            proto = "tcp";
            port = 5432;
          };
          description = "Ports of this workload that the peer's instances may connect to; none when empty. Connections that this workload opens to the peer need the peer's `inbound` instead.";
        };
        options.activeInbound = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = top.idr-lib.enabledValues peer.config.inbound;
          description = "Enabled port grants for this peer.";
        };
        options.module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = ''
            A WireGuard peer in the same mesh cluster can import this module.
            The module sets the importing service's `idr.mesh.id` to `<id>`
            by default. It configures the peer to use the same PSK and trust
            certificates from this service's `idr.mesh.tls`. Both machines
            need access to the PSK's secret source.
          '';
        };
        config.module = {
          idr.mesh.id = lib.mkDefault name;
          assertions = [
            {
              assertion = peer.config.psk != null && peer.config.psk ? source;
              message = "idr.mesh.peers.${name}.module of service ${cfg.id} needs a psk that carries its source, as the secrets of idr.secrets do: the peer's machine provides it too.";
            }
          ];
          idr.mesh.peers.${cfg.id} = {
            psk = top.idr-lib.secretSourceOf peer.config.psk;
            # The peer accepts the certificates that this service issues.
            trust = lib.mkIf (cfg.tls.caSecret != null) ["ca"];
          };
        };
      }));
      default = {};
      description = "Permitted peer services, keyed by their twelve-digit lowercase hexadecimal service IDs. Each peer declares this service too, with the same PSK: by importing `peers.<id>.module`, or itself.";
    };

    tls = {
      caSecret = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        example = lib.literalExpression "config.idr.secrets.valkey-ca";
        description = ''
          Secret with a long random passphrase, which protects
          the key of the service's certificate authority from its peers. With
          it, the service's instances create an authority of their own, share
          it as the value `ca`, and issue the service's `certificates`. Use
          the same passphrase on every instance. A changed passphrase replaces
          the authority, also while some instances still have the previous
          one.
        '';
      };
      certificates = mkOption {
        type = types.attrsOf (types.submodule ({
          name,
          config,
          ...
        }: {
          options = {
            names = mkOption {
              type = types.nonEmptyListOf types.nonEmptyStr;
              example = ["valkey.internal"];
              description = "Names and IP addresses that the certificate is for: those by which peers reach this service. Clients built on BoringSSL, such as Envoy, refuse a certificate of an authority that is limited to an IP address, for its other names too: set `limitNames = false` with an address.";
            };
            days = mkOption {
              type = top.idr-lib.types.atLeast 3;
              default = 7;
              description = "Days for which the certificate is valid. It is issued again each day.";
            };
            spiffe = mkOption {
              type = types.nullOr (types.strMatching "[A-Za-z0-9_-][A-Za-z0-9._-]*(/[A-Za-z0-9_-][A-Za-z0-9._-]*)*");
              default = null;
              example = "worker";
              description = ''
                Path of the SPIFFE ID that the certificate carries as its only
                URI name, `spiffe://<service id>.mesh/<path>`, for a program
                that identifies its callers by such an ID. A peer that trusts the
                authority finds it for the trust domain `<service id>.mesh`
                in `/run/idr-mesh/trust/spiffe.json`.
              '';
            };
            spiffeId = mkOption {
              type = types.nullOr types.str;
              readOnly = true;
              default =
                if config.spiffe == null
                then null
                else "spiffe://${cfg.id}.mesh/${config.spiffe}";
              defaultText = lib.literalMD "`spiffe://<service id>.mesh/<spiffe>`, or null without `spiffe`";
              description = "The certificate's SPIFFE ID.";
            };
            cert = mkOption {
              type = types.str;
              readOnly = true;
              default = "/run/idr-mesh/tls/${name}.pem";
              description = "Where the workload reads the certificate, followed by its chain.";
            };
            key = mkOption {
              type = types.str;
              readOnly = true;
              default = "/run/idr-mesh/tls/${name}.key";
              description = "Where the workload reads the certificate's private key.";
            };
          };
        }));
        default = {};
        example = lib.literalExpression ''{ server.names = ["valkey.internal"]; }'';
        description = "Certificates that the service's authority issues for the workload, by a name of lowercase letters, digits and dashes.";
      };
      limitNames = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether the authority may sign only for the names of `certificates`,
          the names below them and the names listed there before, so that a
          peer that trusts it accepts it for little else. A name that the
          authority may not sign for replaces the authority. An authority
          made without the limit keeps none until its passphrase changes.
        '';
      };
      onRenew = mkOption {
        type = types.enum ["reload" "restart" "none"];
        default = "reload";
        description = ''
          What happens to the running workload when its certificates have
          changed: `reload` for a unit with a reload command that reads them
          again, `restart`, or `none` for a program that follows the files
          by itself.
        '';
      };
    };

    sharedDirectory = mkOption {
      internal = true;
      type = types.str;
      readOnly = true;
      default = (import ./paths.nix {inherit lib;}).shared config.systemd.unitName cfg;
      description = "Host directory containing this workload's shared values and proposals.";
    };

    shared = mkOption {
      type = types.listOf sharedName;
      default = [];
      example = ["ca"];
      description = "Names of JSON values that this service keeps in etcd for its instances and the peers that read them. Root on a machine with an instance proposes a value by moving a file to `/var/lib/idr-mesh/shared/<unit>/<ipv6Prefix with dashes>-<id>/proposals/<name>.json`, as `{\"replaces\": <revision or null>, \"value\": ...}`. The workload reads the stored value as `/run/idr-mesh/shared/<id>/<name>.json`, as `{\"version\": 1, \"revision\": ..., \"value\": ...}`.";
    };

    acknowledgements = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          unit = mkOption {
            type = types.strMatching "[A-Za-z0-9_-]*";
            default = "";
            description = "Relative name of the worker in systemd.services. The empty name selects the main service.";
          };
          lease = mkOption {
            type = sharedName;
            description = "Declared mesh lease the instance must hold to acknowledge this revision.";
          };
          removeField = mkOption {
            type = types.strMatching "[a-zA-Z_][a-zA-Z0-9_-]*";
            description = "Top-level JSON field to remove from the shared value on acknowledgement.";
          };
        };
      });
      default = {};
      description = ''
        Acknowledgements keyed by a name in `idr.mesh.shared`. The worker
        creates an empty file at `acknowledged/<name>/<revision>` in one of
        its runtime directories. Mesh proposes the change only for that revision.
      '';
    };

    reloadOnShared = mkOption {
      type = types.bool;
      default = true;
      description = "Whether to reload the workload when a shared value that it reads changes: one of its own service, or one listed in `peers.<id>.shared`. Only a unit that defines a reload command is reloaded; no unit is restarted.";
    };

    singleton = {
      enable = lib.mkEnableOption "running a single active instance with a stable mesh address";
      address = mkOption {
        type = types.nullOr types.str;
        readOnly = true;
        default =
          if cfg.singleton.enable && cfg.ipv6Prefix != null
          then "${cfg.ipv6Prefix}:${lib.concatMapStringsSep ":" (offset: builtins.substring offset 4 cfg.id) [0 4 8]}:ffff:ffff"
          else null;
        defaultText = lib.literalMD "the service's mesh prefix with instance suffix `ffff:ffff` when singleton mode is enabled";
        description = "Mesh IPv6 address held by the elected instance.";
      };
      units = mkOption {
        type = types.listOf (types.strMatching "[A-Za-z0-9_@.-]+");
        default = [];
        description = "Additional host systemd services, by full name without .service, to start and stop with the active instance. Traffic outside the workload and the declared IKE/ESP flows needs independent fencing.";
      };
      outerPeers = mkOption {
        type = types.listOf (types.strMatching "[0-9A-Fa-f:.]+");
        default = [];
        description = "Literal external IKE peer addresses whose UDP 500/4500 and ESP traffic belongs to this instance and must be fenced on the host.";
      };
      outerAddresses = mkOption {
        type = types.listOf (types.strMatching "[0-9A-Fa-f:.]+");
        default = [];
        description = "Local endpoint addresses for outerPeers. Supply each peer's address family, or leave the list empty to apply the fence on all local addresses.";
      };
      readyFile = mkOption {
        type = types.nullOr (types.strMatching "/run/[^[:space:]]+");
        default = null;
        description = "Readiness file maintained by the active service. If it stays absent for the health timeout, this machine fences the workload and yields to another candidate. Without it, failing idr.mesh.healthChecks do the same.";
      };
      readyMaxAgeSeconds = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "For a readiness file refreshed as a heartbeat, its maximum age in seconds. By default its presence signals readiness.";
      };
      healthTimeoutSeconds = mkOption {
        type = top.idr-lib.types.atLeast 5;
        default = 45;
        description = "Seconds allowed to establish or recover readiness on the elected machine.";
      };
    };

    leases = mkOption {
      type = types.listOf sharedName;
      default = [];
      example = ["registration"];
      description = ''
        Names of leases that one instance of the service holds at a time. Each
        instance reads whether it holds one in
        `/run/idr-mesh/leases/<name>.json`, as `{"version": 1, "held": ..., "until": ...}`:
        it holds the lease while `held` is true and the time, in seconds since
        the epoch, is before `until`. Another instance can take the lease only
        after that.
      '';
    };

    declarations = mkOption {
      type = types.attrsOf (types.submodule ({name, ...} @ declaration: {
        options = {
          file = mkOption {
            type = types.path;
            description = "What the service's instances apply, without secrets: its content is the declaration.";
          };
          secrets = mkOption {
            type = types.listOf top.idr-lib.types.secret;
            default = [];
            example = lib.literalExpression "[config.idr.secrets.users]";
            description = ''
              Secrets that the instances apply with the file, such as keys.
              Their content is a part of the declaration, so a changed secret
              makes a newer declaration. Root on each machine reads them; the
              units that run `check` need not. The shared value holds an
              Argon2id digest of them, which every instance reads, and the
              peers that read the value.
            '';
          };
          lease = mkOption {
            type = types.nullOr sharedName;
            default = null;
            description = "Name of a mesh lease that only an instance following this declaration can hold. Its unit checks both the lease and the declaration before applying changes.";
          };
          check = mkOption {
            type = types.listOf types.str;
            readOnly = true;
            default = [(lib.getExe declarationPackage) "check" "${declaration.config.file}" "/run/idr-mesh/shared/${cfg.id}/${name}.json" "/run/idr-mesh/declarations/${name}.json"];
            defaultText = lib.literalMD "`idr-mesh-declaration check` with the file, the shared value and the instance's declaration";
            description = "Command for a unit of the workload that tells whether the service follows this instance's declaration: it exits with 0 when it does, 1 when it follows another one or none yet, and 2 when that cannot be told, and prints which. With `--json` after it, it prints one JSON object instead, which also gives the generation of the stored declaration.";
          };
        };
      }));
      default = {};
      example = lib.literalExpression ''{provisioning.file = pkgs.writeText "provisioning.json" "{}";}'';
      description = ''
        Declarations that the service's instances apply to a state they share.
        The service follows the one that an instance received last, kept as
        the shared value of the same name: an instance whose declaration is
        another applies nothing.
      '';
    };

    weight = mkOption {
      type = types.ints.between 1 10000;
      default = 1;
      example = 4;
      description = ''
        This instance's capacity relative to the service's other instances,
        for peers that balance load among them. Mesh DNS uses it to choose
        the first address in an answer. Set it per machine.
      '';
    };

    ipv4Placeholder = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Whether the workload has the IPv4 address 192.0.0.8 (RFC 7600) on an
        interface of its own, for programs that do not start without an
        IPv4 interface. Nothing is reachable through it.
      '';
    };

    units = mkOption {
      type = types.listOf (types.strMatching "[A-Za-z0-9_-]+");
      default = [];
      example = ["worker"];
      description = ''
        Further units of the service, as `systemd.services.<name>`, that run in
        its workload: with its network, DNS view and shared values.
      '';
    };

    firewall = {
      input = mkOption {
        type = types.lines;
        default = "";
        example = ''
          tcp dport 9100 accept
        '';
        description = "nftables rules for new mesh connections and every UDP datagram in flows initiated by a peer, before checking the peer's `inbound` ports. What no rule decides and no peer's `inbound` allows is rejected.";
      };
      output = mkOption {
        type = types.lines;
        default = "";
        example = ''
          tcp dport 25 reject
        '';
        description = "nftables rules for what this workload sends over the mesh, which is allowed unless a rule decides otherwise.";
      };
    };
  };
  config = lib.mkIf cfg.enable (lib.mkMerge [
    (lib.optionalAttrs (options ? idr.preset.enable) {idr.preset.enable = lib.mkDefault true;})
    {
      assertions = [
        {
          assertion = lib.all (id: builtins.match serviceIdPattern id != null && lib.all (owner: builtins.match "_[a-z0-9-]{1,62}[.]_(tcp|udp)([.][a-z0-9-]{1,63})?" owner != null) (lib.attrNames cfg.srv.${id})) (lib.attrNames cfg.srv);
          message = "idr.mesh.srv expects peer IDs and owners like _orders._tcp or _orders._tcp.seed.";
        }
        {
          assertion = cfg.initialInstance == null || cfg.instanceName != null;
          message = "idr.mesh.initialInstance needs a named instance.";
        }
        {
          assertion =
            !cfg.singleton.enable
            || cfg.singleton.outerAddresses == []
            || lib.all (peer: lib.any (local: (lib.hasInfix ":" local) == (lib.hasInfix ":" peer)) cfg.singleton.outerAddresses) cfg.singleton.outerPeers;
          message = "idr.mesh.singleton.outerAddresses must include an address of each family in outerPeers or be empty.";
        }
        {
          # The election starts and stops a singleton.
          assertion = !cfg.singleton.enable || (!cfg.rolling.enable && (cfg.healthChecks == {} || cfg.singleton.readyFile == null));
          message = "A singleton mesh service is started and stopped by its election, so it cannot use rolling restarts. Its readiness comes from either idr.mesh.healthChecks or idr.mesh.singleton.readyFile, not both.";
        }
        {
          assertion = lib.all (id: builtins.match serviceIdPattern id != null) (lib.attrNames cfg.peers);
          message = "idr.mesh.peers keys must be twelve lowercase hexadecimal digits.";
        }
        {
          assertion = lib.all (entry: lib.isInt entry.port || entry.port.from <= entry.port.to) (lib.concatMap (peer: peer.activeInbound) (lib.attrValues cfg.peers));
          message = "Port ranges of idr.mesh.peers.<id>.inbound must not end before they start.";
        }
        {
          assertion = !(lib.any (name: lib.hasSuffix ".mesh" name) names);
          message = "idr.mesh.peers names must not be below mesh, which the mesh names itself.";
        }
        {
          assertion = lib.allUnique names;
          message = "Each name in idr.mesh.peers can lead to only one peer.";
        }
        {
          assertion = lib.allUnique cfg.leases;
          message = "Each mesh lease must be declared once, either in idr.mesh.leases or on one declaration.";
        }
        {
          assertion = cfg.tls.caSecret == null || !(cfg.declarations ? ca);
          message = "idr.mesh.declarations.ca would take the shared value ca of idr.mesh.tls.";
        }
        {
          assertion = cfg.tls.certificates == {} || cfg.tls.caSecret != null;
          message = "idr.mesh.tls.certificates are issued only with idr.mesh.tls.caSecret.";
        }
        {
          assertion = lib.all (name: builtins.match "[a-z0-9][a-z0-9-]{0,62}" name != null) (lib.attrNames cfg.tls.certificates);
          message = "idr.mesh.tls.certificates are named with lowercase letters, digits and dashes.";
        }
      ];

      idr.network.units = cfg.units;

      # The instances share their authority as the value ca, and each
      # declaration as a value of its name.
      idr.mesh.leases = lib.filter (lease: lease != null) (map (declared: declared.lease) (lib.attrValues cfg.declarations));
      idr.mesh.shared = lib.optional (cfg.tls.caSecret != null) "ca" ++ lib.optional (cfg.initialInstance != null) cfg.initialInstance ++ lib.optional (cfg.aliases != null) cfg.aliases ++ lib.optional (cfg.dnsFallback != null) cfg.dnsFallback.value ++ lib.attrNames cfg.declarations;

      # A network provider has no daemon. Its active oneshot reports completion
      # of the same network setup as an application.
      process.argv = lib.mkDefault [];

      systemd.service = {name, ...}: let
        main = workload name;
      in
        main
        // {
          serviceConfig = lib.mkMerge [
            (lib.mkIf (config.systemd.mainExecStart == "") {
              DynamicUser = lib.mkDefault true;
            })
            (lib.mkIf (config.systemd.mainExecStart == "" && !cfg.healthChecked) {
              Type = lib.mkOverride 999 "oneshot";
              RemainAfterExit = true;
              Restart = lib.mkOverride 998 "on-failure";
              ExecStart = lib.mkAfter ["${pkgs.coreutils}/bin/test -r /run/idr-mesh/steps/firewall"];
            })
          ];
          wants = main.wants ++ map (unit: "${name}-${unit}.service") cfg.units;
        };

      # Further units join the main unit's workload. The main unit wants them,
      # and they stop once it no longer runs, but its restarts leave them running.
      systemd.services = lib.genAttrs cfg.units (unit: {name, ...}: let
        main = lib.removeSuffix "-${unit}" name;
      in
        lib.recursiveUpdate (workload main) {
          unitConfig.StopWhenUnneeded = true;
        });
    }
  ]);
}
