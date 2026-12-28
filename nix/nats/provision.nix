{
  top,
  jetstream,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  inherit (config.idr) mesh telemetry;
  inherit (config.idr.nats) cluster port provision provisionInterval clientsSettings;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-nats-provision;
  unit = config.systemd.unitName;
  name = "nats-provision";
  runtime = "${name}-${unit}";
  metrics = "/run/${runtime}/metrics.prom";
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  secret = description:
    mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      inherit description;
    };
  resource = types.submodule {
    options = {
      mode = mkOption {
        type = types.enum ["observe" "create" "reconcile"];
        default = "create";
        description = ''
          Observe reports missing or differing resources. Create also creates
          missing resources. Reconcile also updates descriptions and declared
          metadata keys. Other changes need a migration.
        '';
      };
      settings = mkOption {
        type = types.attrsOf (pkgs.formats.json {}).type;
        default = {};
        description = "Native JetStream API configuration. The attribute name supplies the stream name or durable consumer name.";
      };
    };
  };

  accounts = lib.filterAttrs (_: a: a.streams != {} || lib.any (s: s != {}) (lib.attrValues a.consumers)) provision;
  active = accounts != {};
  account = index: label: let
    a = accounts.${label};
    credential = field: "${toString index}-${field}";
    files = lib.filterAttrs (_: value: value != null) {
      inherit (a) password token credentials;
      inherit (a.tls) cert key;
    };
  in {
    secrets = lib.mapAttrs' (field: lib.nameValuePair (credential field)) files;
    spec = lib.nameValuePair label ({
        inherit (a) user streams consumers;
        tls =
          if !a.tls.enable
          then null
          else {
            inherit (a.tls) caFile serverName handshakeFirst;
            certificate =
              if a.tls.cert == null
              then null
              else [(credential "cert") (credential "key")];
          };
      }
      // lib.mapAttrs (field: _: credential field) (removeAttrs files ["cert" "key"]));
  };
  profiles = lib.imap0 account (lib.attrNames accounts);
  files = lib.foldl' (acc: entry: acc // entry.secrets) {} profiles;
  secrets = lib.attrValues files;
  targets = lib.unique (map (s: s.restartTarget) secrets);
  desired = pkgs.writeText "nats-resources.json" (builtins.toJSON (builtins.listToAttrs (map (a: a.spec) profiles)));
  declaration =
    if !active
    then desired
    else
      pkgs.runCommand "nats-declaration.json" {} ''
        ${lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''${program} --check ${desired}''}
        cp ${desired} "$out"
      '';
  address = clientsSettings.host or (clientsSettings.net or "::");
  host =
    if address == "::"
    then "[::1]"
    else if lib.elem address ["0.0.0.0" ""]
    then "127.0.0.1"
    else if lib.hasInfix ":" address
    then "[${address}]"
    else address;
  controller = pkgs.writeText "nats-provision.json" (builtins.toJSON {
    inherit declaration;
    url = "nats://${host}:${toString port}";
    interval = provisionInterval;
    metrics =
      if telemetry.collecting
      then metrics
      else null;
    credentials = lib.attrNames files;
    check = lib.optionals cluster.enable (lib.init mesh.declarations.${name}.check ++ ["/run/${runtime}/loaded.json"]);
    lease =
      if cluster.enable
      then "/run/idr-mesh/leases/${name}.json"
      else null;
  });
in {
  _class = "service";
  key = toString ./provision.nix;
  options.idr.nats = {
    provisionInterval = mkOption {
      type = types.ints.positive;
      default = 300;
      description = "Seconds between checks of the declared JetStream resources. Failed checks retry with backoff up to this interval.";
    };
    provision = mkOption {
      default = {};
      description = ''
        Optional JetStream API resources by local account label. The credentials
        select the account. Removing declarations stops managing those resources
        and leaves messages and consumer positions intact.
      '';
      type = types.attrsOf (types.submodule {
        options = {
          user = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Username of an existing NATS client allowed to manage the specified resources.";
          };
          password = secret "Password of the provisioning user.";
          token = secret "NATS authentication token instead of a username and password.";
          credentials = secret "Operator-issued NATS credentials file containing the user JWT and signing seed.";
          tls = {
            enable = lib.mkEnableOption "TLS on the provisioning connection to the local broker";
            caFile = mkOption {
              type = types.path;
              default = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
              defaultText = lib.literalMD "The Mozilla CA bundle.";
              description = "PEM file of trusted authorities for the broker certificate.";
            };
            serverName = mkOption {
              type = types.nullOr types.nonEmptyStr;
              default = null;
              description = "Expected name in the local broker's certificate. Null uses the connection host.";
            };
            cert = secret "Provisioning client's PEM certificate chain for mutual TLS.";
            key = secret "Private key of the provisioning client's certificate.";
            handshakeFirst = lib.mkEnableOption "TLS before receiving the NATS INFO line";
          };
          streams = mkOption {
            type = types.attrsOf resource;
            default = {};
            description = "JetStream streams by name.";
          };
          consumers = mkOption {
            type = types.attrsOf (types.attrsOf resource);
            default = {};
            description = "Durable consumers by stream name and then consumer name. A stream may be managed separately.";
          };
        };
      });
    };
  };

  config = lib.mkMerge [
    # Publish an empty declaration too, so an older member cannot keep
    # managing resources after a deployment has withdrawn them.
    (mkIf cluster.enable {
      idr.mesh.declarations.${name} = {
        file = declaration;
        inherit secrets;
        lease =
          if active
          then name
          else null;
      };
    })
    (mkIf active {
      assertions = [
        {
          assertion = jetstream;
          message = "Enable settings.jetstream on NATS service ${unit} to provision streams and consumers.";
        }
        {
          assertion = lib.all (a:
            (a.user == null)
            == (a.password == null)
            && lib.count (s: s != null) [a.password a.token a.credentials] <= 1)
          (lib.attrValues accounts);
          message = "For each NATS ${unit} provisioning account give a user and password, a token, or a credentials file. Omit all for other authentication methods.";
        }
        {
          assertion = lib.all (a:
            (a.tls.cert == null)
            == (a.tls.key == null)
            && (a.tls.enable || (a.tls.cert == null && a.tls.serverName == null && !a.tls.handshakeFirst)))
          (lib.attrValues accounts);
          message = "NATS ${unit} provisioning TLS settings require tls.enable and client certificates need both cert and key.";
        }
      ];
      idr.secrets-used = secrets;
      idr.secrets-restarts-units.provision = targets;
      idr.mesh.units = lib.optional mesh.enable "provision";
      idr.network.units = lib.optional (!mesh.enable) "provision";
      systemd.services.provision = {
        description = "Apply NATS ${unit} JetStream resources";
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        wants = targets;
        after = ["${unit}.service"] ++ targets;
        partOf = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = runtime;
          ExecStart = "${program} ${controller} %d";
          LoadCredential = lib.mapAttrsToList (file: s: "${file}:${s.path}") files;
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      idr.telemetry = mkIf telemetry.collecting {
        metrics.nats-provision = {
          format = "prometheus";
          file = metrics;
        };
        alerts.idr-nats.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrNatsProvisionFailed = {
            expr = "idr_nats_provision_failed{${own}} == 1";
            for = "2m";
            annotations.summary = "NATS {{ $labels.source }} cannot apply JetStream declarations on {{ $labels.machine }}.";
          };
          IdrNatsProvisionSlow = {
            expr = "idr_nats_provision_duration_seconds{${own}} > 30 or rate(idr_nats_provision_cpu_seconds_total{${own}}[15m]) > 0.2";
            annotations.summary = "NATS {{ $labels.source }} takes over 30 seconds or a fifth of a CPU to provision on {{ $labels.machine }}.";
          };
        };
      };
    })
  ];
}
