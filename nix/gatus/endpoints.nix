top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  inherit (top) idr-lib;
  mesh = config.idr.mesh or {};
  fromCheck = name: let
    check = mesh.healthChecks.${name} or (throw "No idr.mesh.healthChecks.${name} for this Gatus endpoint.");
    inherit (check) http tcp grpc;
    target = probe: "${mesh.id}.mesh:${toString probe.port}";
    endpoint =
      if http != null
      then {
        url = mkDefault "http${lib.optionalString http.tls "s"}://${target http}${http.path}";
        conditions = ["[STATUS] == ${toString http.status}"];
      }
      else if tcp != null
      then {
        url = mkDefault "tcp://${target tcp}";
        conditions = ["[CONNECTED] == true"];
      }
      else if grpc != null && grpc.service == ""
      then {
        url = mkDefault "grpc://${target grpc}";
        conditions = ["[CONNECTED] == true" "[BODY].status == SERVING"];
      }
      else throw "Gatus can reuse idr.mesh.healthChecks.${name} only for HTTP, TCP or gRPC with an empty service name. Supply native endpoint settings instead.";
  in
    assert lib.assertMsg (mesh.enable or false) "A Gatus endpoint using healthCheck needs an enabled mesh service.";
      endpoint
      // {
        client =
          {
            timeout = mkDefault "${toString check.timeoutSeconds}s";
          }
          // lib.optionalAttrs (http != null) {ignore-redirect = mkDefault true;};
      };
  inherit
    (idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [idr-lib.types.settingsSecret];
    })
    json
    ;
  source = secret:
    if secret ? source
    then idr-lib.secretSourceOf secret
    else throw "A secret exported in idr.gatus-endpoints needs a source that the monitor's machine can read.";
  recipients = endpoint:
    idr-lib.secretSopsFiles
    (idr-lib.secretSettings {
      pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
      name = "gatus-endpoint";
      inherit (endpoint) settings;
    }).secrets;
in {
  _class = "service";
  key = toString ./endpoints.nix;
  options.idr.gatus-endpoints = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      options = {
        healthCheck = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = ''
            Name of an HTTP, TCP or overall gRPC check in this service's
            idr.mesh.healthChecks. Probe the service's mesh name instead of
            the instance's local host. Use a listener reachable by the monitor.
          '';
        };
        settings = mkOption {
          type = types.lazyAttrsOf json;
          description = "One Gatus endpoint, with its attribute name as the default display name.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Import this module on a Gatus service to add the check. Grant network access separately.";
        };
      };
      config = {
        settings =
          {name = mkDefault name;}
          // lib.optionalAttrs (config.healthCheck != null) (fromCheck config.healthCheck);
        module.idr.gatus.settings.endpoints = [(idr-lib.mapSettingsSecrets source config.settings)];
      };
    }));
    default = {};
    description = "Gatus checks offered by this application to status monitors.";
  };
  config = lib.optionalAttrs (options ? idr.secrets-recipients) {
    idr.secrets-recipients = lib.concatMap recipients (lib.attrValues config.idr.gatus-endpoints);
  };
}
