{top, ...}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  inherit (config.idr) mesh telemetry;
  inherit (config.idr.pdns) provision settings;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-pdns-provision;
  unit = config.systemd.unitName;
  name = "pdns-provision";
  runtime = "${name}-${unit}";
  metrics = "/run/${runtime}/metrics.prom";
  active = provision.zones != {};
  enabled = value: lib.elem value [true "yes" "on"];
  key =
    if provision.apiKey == null
    then settings.api-key
    else provision.apiKey;

  records = import ./record-sets.nix {inherit lib;};
  zone = types.submodule {
    options = {
      inherit (records) imports rrsets;
      nameservers = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = [];
        description = "Nameserver FQDNs for zone creation. Leave empty to manage an existing zone. To change them later, declare the apex NS record set.";
      };
      kind = mkOption {
        type = types.enum ["Native" "Master" "Slave"];
        default = "Native";
        description = "PowerDNS kind when creating a zone. Existing zones keep their kind.";
      };
      primaries = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = [];
        description = "Primary server addresses for creating a secondary zone (Slave).";
      };
      dnssec = mkOption {
        type = types.bool;
        default = false;
        description = "Have PowerDNS create signing keys and enable API rectification when creating the zone.";
      };
    };
  };

  zones = lib.mapAttrs' (raw: entry: let
    domain = records.fqdn raw;
  in
    lib.nameValuePair domain {
      inherit (entry) kind dnssec primaries;
      useDefaultSOA = settings ? default-soa-content;
      defaultRectify = enabled (settings.default-api-rectify or true);
      nameservers = map records.fqdn entry.nameservers;
      rrsets = records.resolve domain entry;
    })
  provision.zones;
  desired = pkgs.writeText "pdns-zones.json" (builtins.toJSON zones);
  declaration =
    if !active
    then desired
    else
      pkgs.runCommand "pdns-declaration.json" {} ''
        ${lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) "${program} --check ${desired}"}
        cp ${desired} "$out"
      '';
  controller = pkgs.writeText "pdns-provision.json" (builtins.toJSON {
    inherit declaration;
    inherit (provision) interval;
    address = settings.webserver-address;
    port = settings.webserver-port;
    metrics =
      if telemetry.collecting
      then metrics
      else null;
    check = lib.optionals mesh.enable mesh.declarations.${name}.check;
    lease =
      if mesh.enable
      then "/run/idr-mesh/leases/${name}.json"
      else null;
  });
in {
  _class = "service";
  key = toString ./provision.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Replace the API key and its hash together on PowerDNS ${unit}, or generate settings.api-key alone."
      (lib.optionals (active && provision.apiKey != null && settings.api-key != null && settings.api-key.path != provision.apiKey.path)
        [settings.api-key provision.apiKey]))
  ];

  options.idr.pdns.provision = {
    zones = mkOption {
      type = types.attrsOf zone;
      default = {};
      description = "Zones keyed by absolute DNS name. Removing a declaration leaves the zone and its records in place.";
    };
    apiKey = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "The plaintext API key if settings.api-key holds its hash. Otherwise use the server's key.";
    };
    interval = mkOption {
      type = types.ints.positive;
      default = 300;
      description = "Seconds between drift checks. Failures retry with backoff up to this interval.";
    };
  };

  config = lib.mkMerge [
    # Also publish withdrawals, so an older replica cannot restore removed declarations.
    (mkIf mesh.enable {
      idr.mesh.declarations.${name} = {
        file = declaration;
        lease =
          if active
          then name
          else null;
      };
    })
    (mkIf active {
      idr.pdns.settings.api = lib.mkDefault true;
      assertions = [
        {
          assertion = lib.allUnique (map records.fqdn (lib.attrNames provision.zones));
          message = "Declare each PowerDNS zone only once on ${unit}, including case variants.";
        }
        {
          assertion = enabled settings.api && lib.elem settings.webserver-address ["127.0.0.1" "::1"];
          message = "Enable the local PowerDNS API on loopback to provision ${unit}.";
        }
        {
          assertion = enabled (settings.secondary or false) || !lib.any (z: z.kind == "Slave") (lib.attrValues provision.zones);
          message = "Enable idr.pdns.settings.secondary to fetch declared secondary zones on ${unit}.";
        }
      ];
    })
    (mkIf (active && key != null) {
      idr.secrets-used = [key];
      idr.secrets-restarts-units.provision = [key.restartTarget];
      idr.mesh.units = lib.optional mesh.enable "provision";
      idr.network.units = lib.optional (!mesh.enable) "provision";
      systemd.services.provision = {
        description = "Reconcile PowerDNS zones for ${unit}";
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        wants = [key.restartTarget];
        after = ["${unit}.service" key.restartTarget];
        partOf = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = runtime;
          ExecStart = "${program} ${controller} %d/api-key";
          LoadCredential = ["api-key:${key.path}"];
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      idr.telemetry.metrics.pdns-provision = mkIf telemetry.collecting {
        format = "prometheus";
        file = metrics;
      };
    })
  ];
}
