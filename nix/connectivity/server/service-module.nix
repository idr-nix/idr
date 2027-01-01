# Rendezvous for machines that cannot reach each other yet: Core NATS, over
# which they exchange addresses, in the main unit, and coturn, which tells
# them their public address and relays between them, in the service `turn`.
# Both work without etcd and the mesh, whose first connection they help make.
top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  inherit (top.idr-lib) secretSourceOf;
  inherit (top.idr-lib.types) secret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.connectivity;
  unit = config.systemd.unitName;
  collecting = nats && config.idr.telemetry.collecting;
  monitorPort = 8222;
  exporterPort = 7777;

  withPassword = password: lib.filterAttrs (_: client: client.${password} != null) cfg.clients;
  natsGroups = lib.attrNames (withPassword "natsPassword");
  turnGroups = lib.attrNames (withPassword "turnPassword");
  # Without users, NATS would let anyone in: it only runs for groups that
  # have a password.
  nats = natsGroups != [];

  # A group has two users, a and b. A new password goes to the one that does
  # not have the previous password, so that the sessions made with that one go
  # on. Once it expires, its user is gone until the next change: a session that
  # used the current password there would end with that change.
  #
  # The file that this writes also tells the next run which user has which
  # password. It is as volatile as the sessions.
  assignUsers = pkgs.writers.writeNu "assign-users" ''
    def line []: string -> string { str replace --regex '\r?\n$' "" }

    def main [own: path] {
      let current = $env.CURRENT | line
      let previous = $env.PREVIOUS | line
      if ($current | is-empty) { error make {msg: "The password is empty."} }
      let before = if ($own | path exists) { open --raw $own | from json } else { {a: null, b: null} }
      let user = if $before.a == $current { "a" } else if $before.b == $current { "b" } else if $before.a == $previous { "b" } else { "a" }
      let other = if $user == "a" { "b" } else { "a" }
      let retained = if $previous in [$current ""] { null } else { $previous }
      {version: 1, a: null, b: null} | update $user $current | update $other $retained | to json
    }
  '';
  users = kind: password:
    lib.concatMapAttrs (group: client: {
      "${group}-${kind}-previous" = {
        previousOf = client.${password};
        inherit (client) retainFor;
      };
      "${group}-${kind}-users" = {
        secrets = {
          CURRENT = client.${password};
          PREVIOUS = cfg.loginFiles."${group}-${kind}-previous";
        };
        exec = "${assignUsers} ${cfg.loginFiles."${group}-${kind}-users".path}";
      };
    })
    (withPassword password);
  # coturn leaves out a user whose password is empty.
  turnUser = pkgs.writers.writeNu "turn-user" ''
    def main [user: string] { print --no-newline ($env.USERS | from json | get $user | default "") }
  '';
  turnUsers = lib.listToAttrs (lib.concatMap (group:
    map (user:
      lib.nameValuePair "${group}-${user}" {
        secrets.USERS = cfg.loginFiles."${group}-turn-users";
        exec = "${turnUser} ${user}";
      }) ["a" "b"])
  turnGroups);

  format = pkgs.formats.json {};
  # NATS reads JSON. The passwords join it when the machine writes the file.
  settings = pkgs.runCommand "nats-${unit}.json" {nativeBuildInputs = [cfg.nats.package];} ''
    cp ${format.generate "nats.json" cfg.nats.settings} $out
    ${lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      # The certificate is a file of the machine.
      nats-server -t -c ${format.generate "nats-check.json" (removeAttrs cfg.nats.settings ["tls"])}
    ''}
  '';
  configuration = cfg.loginFiles.nats-config;
  files = [configuration cfg.certificate.cert cfg.certificate.certKey];

  source = "source=${builtins.toJSON unit}";
  target = "{{ $labels.source }} on {{ $labels.machine }}";
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.preset top.self.modules.service.telemetry];

  options.idr.connectivity = {
    # Selecting users can force a reference to a machine secret. The
    # machine collects the names in each service's idr.secrets before
    # resolving any such reference. Keep the same service-scoped names
    # and provide these files through idr.secrets-used instead.
    loginFiles = mkOption {
      type = options.idr.secrets.type or types.raw;
      internal = true;
      readOnly = true;
      description = "Derived login files for the enabled client groups.";
    };
    domain = mkOption {
      type = types.strMatching "[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?";
      example = "connectivity.example.com";
      description = "DNS name of the server, which its certificate covers. It is also the TURN realm.";
    };
    certificate = mkOption {
      type = types.submodule {
        # A generated credential’s certificate has more fields than these.
        freeformType = types.lazyAttrsOf types.raw;
        options = {
          cert = mkOption {
            type = secret;
            description = "The certificate chain in PEM format.";
          };
          certKey = mkOption {
            type = secret;
            description = "The private key in PEM format.";
          };
        };
      };
      example = lib.literalExpression ''top.config.idr.secrets."tls-connectivity-''${meta.id}".certificate'';
      description = "Certificate for `domain`: the `certificate` attribute of a generated key, or the secrets `cert` and `certKey`. NATS and TURN load a renewed one without a restart.";
    };
    caFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Public certificate authority that clients verify the server with, passed on in `endpoint`. `null` for the clients' system roots.";
    };
    natsPort = mkOption {
      type = types.port;
      default = 4222;
      description = "TCP port of NATS with TLS.";
    };
    port = mkOption {
      type = types.port;
      default = 3478;
      description = "UDP port of STUN and TURN.";
    };
    tlsPort = mkOption {
      type = types.port;
      default = 5349;
      description = "Port of STUN and TURN with DTLS over UDP, and with TLS over TCP.";
    };
    public.sources = mkOption {
      type = types.listOf types.str;
      default = [];
      example = lib.literalExpression "top.idr-lib.allNetworks";
      description = "Networks in CIDR notation that may reach the server. With none, nothing is published.";
    };
    clients = mkOption {
      default = {};
      description = ''
        Groups of machines that may use the server, by name. A group only
        separates access to this server: machines of different groups can
        reach each other through it, and authenticate each other themselves.
      '';
      type = types.attrsOf (types.submodule ({
        name,
        config,
        ...
      }: {
        options = {
          natsPassword = mkOption {
            type = types.nullOr secret;
            default = null;
            description = "Password with which the group exchanges messages over NATS. `null` gives it no access.";
          };
          turnPassword = mkOption {
            type = types.nullOr secret;
            default = null;
            description = "Password with which the group allocates TURN relays. `null` gives it no relays; STUN needs no password.";
          };
          retainFor = mkOption {
            type = types.ints.positive;
            default =
              if lib.any (s: (s.source.rotationKey or null) != null) [config.natsPassword config.turnPassword]
              then 172800
              else 86400;
            defaultText = "Two days for generated credentials, one day otherwise.";
            description = "Seconds for which the server and the clients keep accepting and trying a password after it changed.";
          };
          endpoint = mkOption {
            type = types.raw;
            readOnly = true;
            default = {
              inherit (cfg) domain natsPort port tlsPort caFile;
              group = name;
              natsPassword = lib.mapNullable secretSourceOf config.natsPassword;
              turnPassword = lib.mapNullable secretSourceOf config.turnPassword;
              inherit (config) retainFor;
            };
            defaultText = lib.literalMD "the server's address and the group's access to it";
            description = "What a machine of the group needs to use the server, for its `idr.connectivity.server`.";
          };
          endpoints = mkOption {
            type = types.raw;
            readOnly = true;
            default = import ../endpoints.nix lib config.endpoint;
            defaultText = lib.literalMD "the group's STUN, TURN and NATS endpoints";
            description = "Entries for the machine's `idr.connectivity.stun`, `turn` and `nats`. Only protocols available to this group are included.";
          };
        };
      }));
    };
    nats = {
      package = lib.mkPackageOption pkgs "nats-server" {};
      settings = mkOption {
        type = types.submodule {freeformType = format.type;};
        default = {};
        example = {max_connections = 1000;};
        description = "nats-server's configuration. The module adds the users to it.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.all (group: builtins.match "[a-z0-9]([a-z0-9-]*[a-z0-9])?" group != null) (lib.attrNames cfg.clients);
        message = "The groups in idr.connectivity.clients of ${unit} are named with lowercase letters, digits and dashes.";
      }
    ];

    idr.connectivity.loginFiles =
      users "nats" "natsPassword"
      // users "turn" "turnPassword"
      // lib.mapAttrs' (user: lib.nameValuePair "turn-user-${user}") turnUsers
      // lib.optionalAttrs nats {
        nats-config = {
          secrets = lib.listToAttrs (lib.imap0 (index: group: lib.nameValuePair "USERS_${toString index}" cfg.loginFiles."${group}-nats-users") natsGroups);
          exec = pkgs.writers.writeNu "nats-config" ''
            let users = ${builtins.toJSON (builtins.toJSON natsGroups)} | from json | enumerate | each {|group|
              $env | get $"USERS_($group.index)" | from json | select a b | transpose user password
              | where password != null | update user {|entry| $"($group.item)-($entry.user)"}
            } | flatten
            if ($users | is-empty) { error make {msg: "NATS without users would let anyone in."} }
            open ${settings} | upsert authorization.users $users | to json
          '';
        };
      };
    idr.secrets-used =
      lib.attrValues cfg.loginFiles
      ++ lib.concatMap (client: lib.filter (value: value != null) [client.natsPassword client.turnPassword]) (lib.attrValues cfg.clients)
      ++ [cfg.certificate.cert cfg.certificate.certKey];
    idr.secrets-reloads = lib.optionals nats (lib.unique (map (file: file.reloadTarget) files));

    idr.connectivity.nats.settings = {
      server_name = mkDefault unit;
      host = "::";
      port = cfg.natsPort;
      http = "127.0.0.1:${toString monitorPort}";
      tls = {
        cert_file = toString cfg.certificate.cert.path;
        key_file = toString cfg.certificate.certKey.path;
        # A phone's first round trips can take longer than the default of 2.
        timeout = mkDefault 10;
      };
      authorization.default_permissions = let
        subjects = ["idr.connectivity.>" "_INBOX.>"];
      in {
        publish = subjects;
        subscribe = subjects;
      };
      max_payload = mkDefault 65536;
      logtime = mkDefault false;
    };

    idr.network = {
      join = lib.mkIf nats (mkDefault unit);
      units = lib.optional collecting "exporter";
      links.physical.publish = lib.optionalAttrs (nats && cfg.public.sources != []) {
        nats = {
          proto = "tcp";
          port = cfg.natsPort;
          inherit (cfg.public) sources;
        };
      };
    };

    process.argv =
      if nats
      then [(lib.getExe cfg.nats.package) "-c" configuration.path]
      else [(lib.getExe' pkgs.coreutils "true")];
    systemd.service =
      if !nats
      then {
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
      }
      else {
        # NATS refuses to reload a changed listener.
        restartTriggers = [settings];
        serviceConfig = {
          SupplementaryGroups = lib.unique (map (file: file.group) files);
          AmbientCapabilities = lib.optional (cfg.natsPort < 1024) "CAP_NET_BIND_SERVICE";
          ExecStartPost = top.idr-lib.waitForHttp pkgs "NATS" "http://127.0.0.1:${toString monitorPort}/healthz";
          # NATS only logs a configuration that it refuses to reload.
          ExecReload = [
            "${lib.getExe cfg.nats.package} -t -c ${configuration.path}"
            "${lib.getExe' pkgs.coreutils "kill"} -HUP $MAINPID"
          ];
          LimitNOFILE = 1048576;
          Restart = "always";
          RestartSec = 2;
        };
      };
    systemd.services = lib.optionalAttrs collecting {
      exporter = {
        description = "NATS metrics of ${unit}";
        bindsTo = ["${unit}.service"];
        after = ["${unit}.service"];
        wantedBy = ["${unit}.service"];
        serviceConfig = top.idr-lib.hardening.service {
          ExecStart = "${lib.getExe' pkgs.prometheus-nats-exporter "prometheus-nats-exporter"} -addr 127.0.0.1 -port ${toString exporterPort} -varz -healthz -use_internal_server_name http://127.0.0.1:${toString monitorPort}";
          Restart = "always";
          RestartSec = 2;
        };
      };
    };

    services.turn = {
      imports = [top.self.modules.service.coturn];
      idr.mesh.enable = false;
      idr.network.join = mkDefault "${unit}-turn";
      idr.coturn = {
        relay = lib.mkIf (turnGroups != []) "local";
        public.sources = cfg.public.sources;
        settings = {
          realm = cfg.domain;
          listening-port = cfg.port;
          tls-listening-port = cfg.tlsPort;
          cert = cfg.certificate.cert;
          pkey = cfg.certificate.certKey;
          dtls = true;
          # Clients that cannot use UDP come over TLS.
          no-tcp = true;
          no-tcp-relay = true;
          stun-only = turnGroups == [];
          lt-cred-mech = turnGroups != [];
        };
        # An empty user list revokes the last group in the database
        # still used by a draining TURN generation.
        database.users.${cfg.domain} = lib.mapAttrs (user: _: cfg.loginFiles."turn-user-${user}") turnUsers;
      };
    };

    idr.telemetry = {
      metrics = lib.optionalAttrs collecting {
        nats = {
          format = "prometheus";
          tcp = {
            unit = "exporter";
            address = "127.0.0.1";
            port = exporterPort;
          };
        };
      };
      alerts.idr-connectivity-server.rules = lib.optionalAttrs nats (lib.mapAttrsRecursive (_: mkDefault) {
        IdrConnectivityNatsDown = {
          expr = ''up{${source},endpoint="nats"} == 0 or gnatsd_healthz_status{${source}} != 0'';
          for = "5m";
          annotations.summary = "NATS of the connectivity server ${target} does not answer: machines that it introduces to each other cannot find new paths.";
        };
        IdrConnectivityNatsSlowConsumers = {
          expr = "increase(gnatsd_varz_slow_consumers{${source}}[15m]) > 0";
          annotations.summary = "NATS of the connectivity server ${target} dropped clients that read too slowly.";
        };
        IdrConnectivityNatsConnectionsHigh = {
          expr = "gnatsd_varz_connections{${source}} > 0.8 * gnatsd_varz_max_connections{${source}}";
          for = "5m";
          annotations.summary = "NATS of the connectivity server ${target} has over 80% of the connections that it accepts.";
        };
      });
    };
  };
}
