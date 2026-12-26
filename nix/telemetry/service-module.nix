# What a modular service, and each of its sub-services, emits. The NixOS
# module injects this into every modular service and sets the values that
# only the machine knows; IDR's service modules also import it, so that they
# evaluate without it.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  endpoints = import ./endpoints.nix {inherit lib top;};
  declared = endpoints.options {
    unit = {
      type = types.nullOr types.str;
      example = "worker";
      description = "The unit of the service, by its name under `systemd.services`, in whose network namespace the program listens; the service's main unit when null.";
    };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;

  options.idr.telemetry =
    declared
    // {
      otlp =
        declared.otlp
        // {
          grpc = mkOption {
            type = types.nullOr types.str;
            readOnly = true;
            description = "Where the program sends OTLP over gRPC, as `host:port`, which the machine sets: null unless the service declares a signal of format `otlp`.";
          };
          http = mkOption {
            type = types.nullOr types.str;
            readOnly = true;
            description = "Where the program sends OTLP over HTTP, as `host:port`, which the machine sets: null unless the service declares a signal of format `otlp`.";
          };
        };
      pyroscope =
        declared.pyroscope
        // {
          address = mkOption {
            type = types.nullOr types.str;
            readOnly = true;
            description = "Where the program sends profiles with a Pyroscope SDK, as `host:port`, which the machine sets: null unless the service declares profiles of format `pyroscope`.";
          };
        };
      collecting = mkOption {
        type = types.bool;
        default = false;
        internal = true;
        description = "Whether a collector runs on the machine, which the machine sets. A module can run a writer of telemetry only then.";
      };
      networkNamespace = mkOption {
        type = types.nullOr types.str;
        readOnly = true;
        internal = true;
        description = "Network namespace path of the main unit for telemetry helpers, or null in the root namespace.";
      };
      collector = {
        enable = mkOption {
          type = types.bool;
          default = false;
          description = "Whether this service is the machine's collector, which the module of a collector sets. A machine has one at most.";
        };
        inventory = mkOption {
          type = types.nullOr types.raw;
          readOnly = true;
          internal = true;
          description = "For the collector, which the machine sets when it collects: the machine's sources, where the collector finds what each one emits, and their alert groups. The names of the collector's units must not depend on it.";
        };
      };
    };

  options.services = mkOption {
    # Its options are this module's, listed once.
    visible = false;
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [(lib.modules.importApply ./service-module.nix top)];
    });
  };

  config.assertions = endpoints.checks {
    telemetry = config.idr.telemetry;
    prefix = "idr.telemetry";
    unitExists = unit:
      config.systemd.services
      ? ${
        if unit == null
        then ""
        else unit
      };
  };
}
