# The options of a nix-grpc-daemon workload, `idr.nix-grpc-store`: those of
# nix-grpc-store's own NixOS module, by its names, where a file may also be a
# runtime secret, and those that a mesh workload adds. `extraFlags` reaches
# the rest.
{
  top,
  lib,
  packages,
  user,
  # The module that a farm's member offers to its gateway, from the
  # member's `farm`.
  farmModule,
}: let
  inherit (lib) mkOption types;
  role = types.enum ["read-only" "write" "trusted"];
  # A file that the daemon reads on the machine: a path, as of a mesh
  # certificate or a public file in the store, or a runtime secret.
  file = types.either types.path top.idr-lib.types.secret;
  port = types.ints.between 1 65535;
  # `host:port`, an IPv6 address in brackets.
  address = types.addCheck (types.strMatching "(\\[[^]]+]|[^]:[]+):[1-9][0-9]{0,4}") (value: lib.toInt (lib.last (builtins.match ".*:([0-9]+)" value)) <= 65535);
  meshId = types.strMatching "[0-9a-f]{12}";
  pattern = types.nonEmptyStr;
  inherit (import ./types.nix {inherit lib;}) tunnelName tunnelSpiffeId;
in {
  package = mkOption {
    type = types.package;
    default = packages.server;
    defaultText = lib.literalMD "nix-grpc-store, built from IDR's pinned source";
    description = ''
      Package with `nix-grpc-daemon`, of nix-grpc-store 1.x. Its builds need
      the nix-daemon behind it to speak worker protocol 1.37, as Nix 2.35
      does.
    '';
  };
  listen = mkOption {
    type = address;
    default = "[::]:50051";
    example = "[::]:8443";
    description = ''
      Address that nix-grpc-daemon listens on in the workload's namespace,
      as `host:port`, with an IPv6 address in brackets. A peer reaches the
      port at `<mesh id>.mesh` when its entry in `idr.mesh.peers` lists it in
      `inbound`. Other machines reach it when `idr.network.links.physical.publish` lists it.
      Peers, a farm's balancer and the ingress gateways connect to the
      workload's mesh IPv6 address, which the default includes.
    '';
  };
  roles = mkOption {
    type = types.addCheck (types.listOf (types.enum ["builder" "scheduler"])) (roles: roles != []);
    default = ["builder" "scheduler"];
    description = ''
      `builder` runs the builds that the scheduler assigns to it, on the
      nix-daemon behind it. `scheduler` keeps the queue. With both and
      without `farm`, nix-grpc-daemon schedules onto itself and needs no
      other node.
    '';
  };
  workerName = mkOption {
    type = types.nullOr types.str;
    default = null;
    example = "builder-1";
    description = ''
      Name in build log prefixes, error messages and `nix_grpc_build_info`,
      and of a tunnelled builder. Defaults to the persistent mesh instance
      name, or to the host name outside the mesh.
    '';
  };
  logLevel = mkOption {
    type = types.enum ["info" "debug"];
    default = "info";
    description = "`info` logs sessions, transfers and builds, one line each; `debug` also path queries and the start of each call.";
  };

  proxySocket = mkOption {
    type = types.addCheck types.str (socket: lib.hasPrefix "/" socket && socket != "/");
    defaultText = lib.literalMD "the socket of `backend.daemon`";
    example = "/run/custom-nix/socket";
    description = ''
      The absolute socket path of the nix-daemon behind the workload. Give
      it as it appears on disk. IDR escapes it when constructing a store
      URI. Another than that of `backend.daemon` is a nix-daemon of your
      own, which idr leaves as it is. It must:

      - keep its paths in `/nix/store`, its database and logs under
        `/nix/var`, as the machine's nix-daemon does.
      - speak worker protocol 1.37 or newer for builds.
      - admit `user` in its `allowed-users`, and in its `trusted-users`
        when `backend.trusted` says so.
      - substitute from the farm's cache with its keys,
        `narinfo-cache-negative-ttl = 0` and its read credentials.
      - have the socket where the workload sees it, not under `/tmp` or
        `/home`.
    '';
  };
  backend = {
    daemon = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      example = "farm-builds";
      description = ''
        The nix-daemon that idr configures for the workload, the machine's
        own when null. Otherwise, the service `system.services.<name>` of the
        same machine that imports `modules.service.nix-daemon`, with a store
        of its own. idr makes the workload a client of that nix-daemon, and a
        trusted one when `backend.trusted` says so. With `niks3`, idr points
        the nix-daemon at the cache.
        Every query, import, build, log and upload goes to that
        nix-daemon, which owns the roots, the configuration and the garbage
        collection.
        For a nix-daemon that idr does not configure, set `proxySocket`
        instead.
      '';
    };
    nixDaemon = mkOption {
      type = types.nullOr types.raw;
      default = null;
      internal = true;
      description = "The `idr.nix-daemon` of the service that `daemon` names, which the machine gives.";
    };
    managed = mkOption {
      type = types.bool;
      readOnly = true;
      internal = true;
      description = "Whether the nix-daemon behind the workload is one that idr configures.";
    };
    store = mkOption {
      type = types.str;
      readOnly = true;
      internal = true;
      description = "The store URI of the nix-daemon behind the workload.";
    };
    netrc = mkOption {
      type = types.nullOr types.raw;
      readOnly = true;
      internal = true;
      description = "The netrc file of the cache, as a secret, for the nix-daemon behind the workload.";
    };
    units = mkOption {
      type = types.listOf types.str;
      defaultText = lib.literalMD "the socket unit of `backend.daemon`, none for a `proxySocket` of your own";
      example = ["custom-nix-daemon.socket"];
      description = "Units that the workload wants and starts after: those that give the nix-daemon's socket.";
    };
    nixConfDir = mkOption {
      type = types.nullOr types.str;
      defaultText = lib.literalMD "that of `backend.daemon`; the machine's `/etc/nix` for a `proxySocket` of your own";
      example = "/etc/custom-nix";
      description = ''
        The directory of the `nix.conf` that the workload reads, as
        `NIX_CONF_DIR`: the systems, features, `max-jobs`, substituters and
        trusted keys that it offers and trusts are those, and not the
        daemon's own. Give that of a nix-daemon of your own whose settings
        differ from the machine's. `/etc/nix` when null.
        A deployment that changes this file, or the `nix.conf` of the
        machine or of `backend.daemon` where this one can include it,
        restarts the workload.
      '';
    };
    nixConfFiles = mkOption {
      type = types.listOf types.path;
      default = [];
      internal = true;
      description = "The store files of the `nix.conf` that the workload reads, which the machine gives.";
    };
    trusted = mkOption {
      type = types.bool;
      readOnly = true;
      description = ''
        Whether the workload is a trusted user of the nix-daemon behind it.
        The workload is one when it has the `builder` role. It is one also
        when its callers may be `trusted`, by `trustClients`, an access rule,
        `anonymousRole` or a token's `admin` scope. Builds by derivation path
        and unsigned imports need that. nix-grpc-daemon's own access rules
        then decide what a caller may do. A nix-daemon of
        `modules.service.nix-daemon` distinguishes
        its clients only by its socket's group: it then trusts every client.
      '';
    };
  };
  user = mkOption {
    type = types.str;
    default = user;
    defaultText = lib.literalMD "derived from the systemd unit name";
    readOnly = true;
    description = "The workload's user, as the machine's nix-daemon sees it: for the `allowed-users` and `trusted-users` of a nix-daemon of your own, at `proxySocket`. Also the name of its cache directory under `/var/cache`.";
  };

  networkTrust = mkOption {
    type = types.bool;
    default = false;
    description = ''
      Run without telling callers apart: with no client certificates and no
      tokens, every caller that can reach the port has `write`, or `trusted`
      with `trustClients`. Only for a port that is not published, whose
      peers are all trusted alike.
    '';
  };
  trustClients = mkOption {
    type = types.bool;
    default = false;
    description = ''
      Give callers `trusted` instead of `write` while `accessRules` is
      empty. With rules, a caller that matches none stays refused.
    '';
  };
  accessRules = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Use this rule when assigning callers a role.";
        };
        priority = mkOption {
          type = types.int;
          description = "Order of this rule. Lower numbers come first. Each enabled rule needs a distinct priority.";
        };
        cn = mkOption {
          type = pattern;
          example = "ci-*";
          description = ''
            Glob pattern for the common name of the caller's certificate. A
            pattern that starts with `spiffe://` is for its SPIFFE ID
            instead, and its `*` stays within one path segment.
          '';
        };
        role = mkOption {
          type = role;
          description = "Role of the callers that the pattern matches first.";
        };
      };
    });
    default = {};
    example = {
      ci = {
        priority = 10;
        cn = "ci-*";
        role = "trusted";
      };
      others = {
        priority = 20;
        cn = "*";
        role = "read-only";
      };
    };
    description = ''
      The first matching rule in order of increasing priority sets the
      certificate holder's role. A caller that matches none is refused.
      With an empty set, every caller with a certificate has `write`, or
      `trusted` with `trustClients`.
    '';
  };
  anonymousRole = mkOption {
    type = types.nullOr role;
    default = null;
    example = "read-only";
    description = "Role of callers without a certificate and without a token, which are refused when null.";
  };
  trustedProxies = mkOption {
    type = types.listOf pattern;
    default = [];
    example = ["spiffe://aaaaaaaaaaaa.mesh/nix-grpc-gateway"];
    description = ''
      Patterns, as in `accessRules`, of the certificates of proxies that end
      callers' TLS. From such a peer, the caller is whom its
      `x-forwarded-client-cert` header or forwarded token names, and nobody
      without one. A proxy that an access rule would also match must be
      listed here, or its callers would have the proxy's own role.
    '';
  };
  oidc = mkOption {
    default = null;
    example = lib.literalExpression ''
      {
        providers.ci = {
          issuer = "https://token.actions.githubusercontent.com";
          audience = "nix-builder";
          rules = [
            {
              bound_claims = {repository = ["example/app"]; ref = ["refs/heads/main"];};
              scopes = ["admin"];
            }
            {bound_claims.repository = ["example/*"]; scopes = ["read"];}
          ];
        };
      }
    '';
    description = ''
      Issuers of the bearer tokens that the daemon accepts, as
      nix-grpc-store's `--oidc-config` file has them: `providers.<name>`
      with `issuer`, `audience`, `rules` of `bound_claims`, `bound_subject`
      and `scopes`, and the rest, and `allow_insecure`. Every field is
      written as it is given, at every level; a field left out is absent.

      The scopes `read`, `write` and `admin` give the roles `read-only`,
      `write` and `trusted`. A certificate that an access rule matches comes
      before a token. Provider names are of your choice. Logs and metrics
      name a caller as `oidc:<name>:<sub>`.
    '';
    type = types.nullOr (types.submodule {
      freeformType = types.attrsOf types.json;
      options.providers = mkOption {
        description = "Issuers by a name of your choice, each with the fields of nix-grpc-store's providers.";
        type = types.attrsOf (types.submodule {
          freeformType = types.attrsOf types.json;
          options = {
            bearer_token_file = mkOption {
              type = types.nullOr file;
              default = null;
              description = ''
                A token that the daemon presents to the issuer when it reads
                its keys, and whose `iss` it takes when `issuer` is left out.
                Accepts a path or a runtime secret.
              '';
            };
            ca_file = mkOption {
              type = types.nullOr file;
              default = null;
              description = "PEM trust bundle for HTTPS to this issuer, as a path or runtime secret.";
            };
          };
        });
      };
    });
  };

  tls = {
    certFile = mkOption {
      type = types.nullOr file;
      default = null;
      example = lib.literalExpression "top.config.idr.secrets.\"tls-<role id>\".certificate.cert";
      description = "nix-grpc-daemon's certificate with its chain, in PEM, as a path or a runtime secret. nix-grpc-daemon reads a renewed one within seconds. It presents the same certificate to its scheduler, and to niks3 unless `niks3.clientCertFile` names another. Uploads to niks3 take a renewed one only when nix-grpc-daemon starts again, so give niks3 that option when it verifies the certificate.";
    };
    keyFile = mkOption {
      type = types.nullOr file;
      default = null;
      description = "The private key of `certFile`, as a runtime secret or a path outside the store.";
    };
    clientCaFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = lib.literalExpression ''top.config.idr.secrets."builder-ca-<role id>".certificate.caBundle'';
      description = ''
        PEM certificates of the authority that signs callers' certificates.
        A caller's certificate is then verified, and `accessRules` tell its
        role by its common name: whoever holds the authority's key chooses
        every name.
      '';
    };
    clientSpiffeBundlesFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = "/run/idr-mesh/trust/spiffe.json";
      description = ''
        A SPIFFE bundle map, in place of `clientCaFile`: a caller's
        certificate must lead to the authorities of the trust domain in its
        own SPIFFE ID, so that no domain's authority can sign for another's.
        The daemon reads a changed file within seconds.
      '';
    };
    mesh = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Use a certificate of the service's own mesh authority
          (`idr.mesh.tls`): for the names in `names`, and with the SPIFFE ID
          `spiffe://<mesh id>.mesh/<spiffe>`. Callers are then told by the
          SPIFFE IDs of the mesh services that this one trusts, read from
          `/run/idr-mesh/trust/spiffe.json`, unless `clientCaFile` is set.
        '';
      };
      names = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = [];
        example = ["builder.internal"];
        description = "Names of the certificate besides `<mesh id>.mesh`.";
      };
      spiffe = mkOption {
        type = types.str;
        default = "nix-grpc-store";
        description = "Path of the certificate's SPIFFE ID.";
      };
    };
  };

  farm = mkOption {
    default = null;
    description = ''
      The farm that this workload is a member of, and the Envoy gateway that
      balances it. The gateway connects to the member. A builder takes its
      work from the farm's active scheduler through the gateway, and clients
      reach the farm there. The gateway's service imports `module`.

      Only the gateway reaches the member's port, without TLS. The member
      takes a caller without a token for one of the farm's own nodes,
      `trusted`: the gateway passes no client without a token.
      With `tls.mesh.enable`, the member and the gateway know each other
      by their mesh certificates instead, and clients' certificates count.
    '';
    type = types.nullOr (types.submodule ({config, ...}: {
      options = {
        gateway = mkOption {
          type = types.nonEmptyStr;
          example = "public";
          description = "The name under `idr.envoy.gateways` of the gateway that balances the farm, where its mesh ID and PSK are.";
        };
        name = mkOption {
          type = types.strMatching "[a-z0-9]([a-z0-9-]*[a-z0-9])?";
          example = "ci";
          description = ''
            The farm's name, the same on all its nodes, by which the gateway
            tells it from other farms that it balances. It names the
            gateway's `idr.nix-grpc-store-farm.<name>` and its resources
            in Envoy. Farms on one gateway have `nodesPort` and
            `meshClients.port` of their own.
          '';
        };
        domains = mkOption {
          type = types.listOf types.nonEmptyStr;
          default = [];
          example = ["farm.example.com"];
          description = ''
            Host names under which the gateway serves the farm to clients
            with tokens, at whatever port, in the route table that the
            gateway entry's `ingress.routes` names. A client's address is
            one of them, with the gateway's port unless that is 443. The
            gateway takes them from the service with the `scheduler` role.
          '';
        };
        systems = mkOption {
          type = types.nullOr (types.listOf types.str);
          default = null;
          example = ["x86_64-linux" "aarch64-linux"];
          description = ''
            The systems of the farm's dialled builders, each a group that the
            gateway balances. When null, this machine's. The gateway takes
            them from the service with the `scheduler` role. A system that
            only tunnelled builders offer goes in the gateway's
            `idr.nix-grpc-store-farm.<name>.tunnel.systems` instead.
          '';
        };
        meshClients = {
          port = mkOption {
            type = types.nullOr port;
            default = null;
            example = 50061;
            description = ''
              The gateway's port for `services`, on the mesh only and
              without TLS. The gateway takes it from the service with the
              `scheduler` role.
            '';
          };
          services = mkOption {
            type = types.listOf meshId;
            default = [];
            description = ''
              Mesh services that use the farm at `port` without a
              credential, each a declared peer of the gateway. The nodes
              take them for the farm's own, `trusted`, or, with
              `tls.mesh.enable`, as callers with their `anonymousRole`.
            '';
          };
        };
        nodesPort = mkOption {
          type = port;
          default = 50052;
          description = "The gateway's port for the farm's own nodes, on the mesh only.";
        };
        spiffe = mkOption {
          type = types.str;
          default = "nix-grpc-gateway";
          description = "Path of the gateway's SPIFFE ID, with `tls.mesh.enable`.";
        };
        members = mkOption {
          type = types.listOf meshId;
          default = [];
          description = ''
            Mesh IDs of the farm's other services, which a scheduler admits
            as builders when the gateway forwards them from its nodes' port.
            This service's own ID is always among them.
          '';
        };
        tunnel = {
          names = mkOption {
            type = types.listOf tunnelName;
            default = [];
            example = ["worker-*"];
            description = ''
              Which certificates of the tunnels' authority may open a tunnel
              to the gateway, by common name, which then names the builder.
              `*` stands for any characters. With `tls.mesh.enable`, the
              node admits these names as builders, `trusted`, and the
              gateway refuses clients of these names: list only the names of
              builders' certificates.
            '';
          };
          spiffeId = mkOption {
            type = types.nullOr tunnelSpiffeId;
            default = null;
            example = "spiffe://example.org/farm/worker/";
            description = ''
              Which certificates of the tunnels' authority without a common
              name may open a tunnel, by SPIFFE ID. This prefix followed by
              one more segment, which names the builder, as SPIRE issues
              them. With `tls.mesh.enable`, the node admits them as
              builders, `trusted`. Not of the mesh's trust domains, which
              end in `.mesh`.
            '';
          };
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = ''
            Module for the gateway's Envoy service to import, in place of
            the gateway entry's own. It peers the two services and gives the
            gateway `modules.service.nix-grpc-store-farm`, under the farm's
            `name`, with what the farm's two sides must agree on:

            - this service and `members`, as the farm's members.
            - with the `scheduler` role: this service as the scheduler's,
              and its `domains`, `systems`, `meshClients` and its gateway
              entry's route table.
            - the nodes' port.
            - whether they know each other by mesh certificates.
            - the SPIFFE paths.
            - the tunnelled builders' names.

            It makes the gateway an ingress and enables the HTTP redirect
            listener without publishing its port. If the gateway serves no
            domains, set `idr.envoy.httpRedirect.enable = false`.
          '';
        };
      };
      config.module = farmModule config;
    }));
  };
  scheduler = mkOption {
    type = types.nullOr types.str;
    default = null;
    example = "scheduler.example.com:443";
    description = ''
      Where a builder finds its scheduler, as `host:port`, or
      `http://host:port` for a connection without TLS. When null, a
      farm's member registers at its gateway's port for nodes, and a
      node with both roles and no `farm` schedules onto itself. The
      connection presents `tls.certFile`, also when `schedulerTokenFile`
      is set.
    '';
  };
  schedulerTokenFile = mkOption {
    type = types.nullOr file;
    default = null;
    description = "A bearer token for the scheduler, beside the certificate, as a runtime secret. The daemon reads a changed one again.";
  };
  advertise = mkOption {
    type = types.nullOr types.str;
    default = null;
    example = "[fd00::7]:50051";
    description = ''
      The `IP:port` at which the balancer reaches this builder, which the
      scheduler passes on. By default the workload's own mesh address with
      the port of `listen`, read when the daemon starts. Outside the mesh
      the daemon uses `listen` by default.
    '';
  };
  tunnel = {
    balancers = mkOption {
      type = types.listOf address;
      default = [];
      example = ["farm.example.com:9000"];
      description = ''
        For a builder that the balancer cannot connect to: the `host:port`
        of each balancer's tunnel port, to which the builder connects and
        through which it receives its builds. A name with several
        addresses stands for all of them. The farm knows the builder by its
        certificate's name, followed by `workerName`: the common name, which
        must be the last entry of the subject, or, without one, the last
        segment of its SPIFFE ID. idr's balancer takes the names of its
        `tunnel.names` and the SPIFFE IDs of its `tunnel.spiffeId`.
      '';
    };
    count = mkOption {
      type = types.nullOr (types.ints.between 1 256);
      default = null;
      description = "Tunnels to each balancer address, 4 when null: at least the balancer's `tunnel.threads`.";
    };
  };
  maxJobs = mkOption {
    type = types.nullOr (types.ints.between 1 63);
    default = null;
    description = ''
      Builds at once, by default the `max-jobs` of the Nix configuration.
      Workloads that share a nix-daemon share its capacity: divide it among
      them.
    '';
  };
  lookupThreads = mkOption {
    type = types.nullOr (types.ints.between 1 1024);
    default = null;
    description = "Cache lookups that a scheduler runs at once, 32 when null.";
  };
  extraSystems = mkOption {
    type = types.listOf types.str;
    default = [];
    example = ["aarch64-linux"];
    description = ''
      Systems that a builder offers besides the `system` and
      `extra-platforms` of the Nix configuration, for builds that the
      nix-daemon passes on. Offering a system installs nothing that builds
      for it.
    '';
  };
  minFree = mkOption {
    type = types.strMatching "[0-9]+[KkMmGgTt]?";
    default = "10G";
    description = "A builder takes no new builds while the file system of the store behind it, a `backend.daemon`'s `root` included, has less free space. `0` never refuses. It frees nothing, and Nix's `min-free` collects garbage only while the nix-daemon behind it builds or adds paths: set that above this value.";
  };

  niks3 = mkOption {
    default = null;
    description = ''
      The farm's niks3 cache, which every node publishes to and substitutes
      from, and through which several schedulers agree on the active one.
      Schedulers of one niks3 database are one farm's.
    '';
    type = types.nullOr (types.submodule {
      options = {
        package = mkOption {
          type = types.package;
          default = packages.niks3;
          defaultText = lib.literalMD "IDR's `niks3` package";
          description = "Package with the `niks3` client, 1.18.0 or newer. From 1.19.0, with a niks3 server of 1.19.0 or newer, the logs of failed builds reach the cache.";
        };
        url = mkOption {
          type = types.strMatching "https?://.+";
          example = "https://niks3.example.com";
          description = "Address of niks3's API.";
        };
        cacheUrl = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "https://cache.example.com";
          description = "The cache URL to add to the IDR-managed nix-daemon's substituters. Leave unset when substitution is already configured.";
        };
        publicKeys = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["cache.example.com-1:…"];
          description = "Signing keys to add to the IDR-managed nix-daemon's trusted keys.";
        };
        tokenFile = mkOption {
          type = types.nullOr file;
          default = null;
          description = ''
            A bearer token for niks3's API, as a runtime secret: for the
            daemon's own calls, and for uploads unless `pushFlags` gives
            them a token command. It does not open the cache for reading.
          '';
        };
        clientCertFile = mkOption {
          type = types.nullOr file;
          default = null;
          description = "A client certificate for niks3. When null, nix-grpc-daemon presents `tls.certFile`, also beside `tokenFile`. A runtime secret that changes restarts nix-grpc-daemon, whose uploads read it only at its start.";
        };
        clientKeyFile = mkOption {
          type = types.nullOr file;
          default = null;
          description = "The key of `clientCertFile`.";
        };
        netrcFile = mkOption {
          type = types.nullOr file;
          default = null;
          description = ''
            A netrc file with the credentials that read a private cache, as
            a runtime secret, for nix-grpc-daemon's own reads. The
            nix-daemon needs them too: the file becomes its `netrc-file`, in
            place of `/etc/nix/netrc`. `cacheCredentials` makes it for the
            host of `cacheUrl`.
          '';
        };
        cacheCredentials = mkOption {
          default = null;
          description = ''
            The credentials that read a private cache at `cacheUrl`, of which
            the machine makes the `netrcFile`.
          '';
          type = types.nullOr (types.submodule {
            options = {
              user = mkOption {
                type = types.strMatching "[^[:space:]\"\\\\]+";
                default = "nix-grpc-store";
                description = "The user name that Nix sends with the password. A cache that reads a token takes any.";
              };
              password = mkOption {
                type = top.idr-lib.types.secret;
                description = "The password, or token, as a runtime secret.";
              };
            };
          });
        };
        pushFlags = mkOption {
          type = types.listOf types.str;
          default = [];
          example = lib.literalExpression ''["--max-concurrent-uploads" "8" "--auth-token-script" "''${tokenCommand} --audience niks3"]'';
          description = ''
            Further flags of `niks3 push`, the uploads' helper, which the
            store and its arguments show. `--auth-token-script` names a
            command, from the store, that prints
            `{"token": "…", "expires_at": "<RFC 3339>"}` and that niks3
            runs again before the token expires: uploads then use its
            token rather than `tokenFile`, which the daemon's own calls
            keep. The command runs as the workload, in its sandbox, and
            reads its credentials from files.
          '';
        };
      };
    });
  };

  metricsListen = mkOption {
    type = types.nullOr address;
    default = null;
    example = "[::]:9464";
    description = ''
      Address for Prometheus metrics at `/metrics`, in the workload's
      namespace, as `host:port`; none when null. A peer reads them when
      `idr.mesh.peers.<id>.inbound` lists the port. Use a loopback address
      for local access. The telemetry collector scrapes IP literals and
      `localhost` directly in the workload's namespace.
    '';
  };
  endpoints = mkOption {
    type = types.attrsOf types.raw;
    readOnly = true;
    internal = true;
  };
  # The netrc file that the workload and its nix-daemon read.
  netrc = mkOption {
    type = types.nullOr types.str;
    readOnly = true;
    internal = true;
  };
  sandbox = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Have the daemon confine itself after its start, with Landlock: it
        writes only its temporary directory, runs programs only from the
        store, and listens only on its ports. This confines the daemon and
        what it starts, not the builds, which the nix-daemon runs.
      '';
    };
    writePaths = mkOption {
      type = types.listOf types.path;
      default = [];
      description = "Further directories that the daemon may write.";
    };
  };
  stopTimeout = mkOption {
    type = types.ints.positive;
    description = ''
      Seconds that a stop or restart gives a builder to finish and publish
      the builds that clients asked for, 86400, a day, by default. It takes
      no new builds meanwhile. Then the remaining builds are canceled, and
      their clients go to another builder. A scheduler alone stops at once.
    '';
  };
  extraFlags = mkOption {
    type = types.listOf types.str;
    default = [];
    description = "Further flags of nix-grpc-daemon, after idr's. A flag that an option here sets is refused.";
  };
}
