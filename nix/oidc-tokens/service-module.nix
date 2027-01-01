# A workload's OIDC tokens, each kept current in its files by a unit of the
# workload, which reaches the issuer as the workload's other programs do.
# The machine's oidc-tokens module makes the files' directories and groups,
# and tells the files' followers.
top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.oidc-tokens;
  shared = import ./token.nix {inherit top lib;};
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  owner = config.systemd.unitName;
  mesh = config.idr.mesh.enable;
  # The token's unit, under the workload's `systemd.services`.
  unitOf = name: "oidc-token-${name}";
  units = map unitOf (lib.attrNames cfg);
  services = map (name: "${(shared.parts owner name).unit}.service") (lib.attrNames cfg);
  confidential = lib.filterAttrs (_: token: token.clientSecret != null) cfg;
  egressed = lib.filterAttrs (_: token: token.egress != null) cfg;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.oidc-tokens = mkOption {
    default = {};
    description = ''
      The workload's OIDC tokens, by name, for what calls without a login at
      each use. A unit of the workload gets each from its issuer, and the
      next after two thirds of its life. The machine imports
      `modules.nixos.oidc-tokens`.
    '';
    example = lib.literalExpression ''
      {
        niks3 = {
          issuer = "https://auth.example.com";
          clientId = "farm-ci";
          clientSecret = config.idr.secrets.oidc-client-secret;
          files.token.template = "$ACCESS_TOKEN";
        };
      }
    '';
    type = shared.type {
      inherit (config.idr) secrets;
      inherit owner;
      extra.egress = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        example = "outbound";
        description = ''
          Name under `idr.envoy.gateways` of the gateway whose egress reaches
          the issuer. The issuer's host becomes the gateway's `egress.hosts`,
          unless another of the workload's `idr.mesh.peers` keeps it in the
          mesh. List there the `host:port` of each of the issuer's
          endpoints that differs from the issuer's.
        '';
      };
    };
  };

  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry.alerts = lib.mkIf (cfg != {} && config.idr.telemetry.collecting) (shared.alerts owner);
    })
    {
      assertions = shared.assertions cfg;

      idr.secrets = shared.secrets owner cfg;
      idr.secrets-used = lib.mapAttrsToList (_: token: token.clientSecret) confidential;
      idr.secrets-restarts-units = lib.mapAttrs' (name: token: lib.nameValuePair (unitOf name) [token.clientSecret.restartTarget]) confidential;

      idr.envoy.gateways = lib.mkMerge (lib.mapAttrsToList (_: token: let
          gateway = config.idr.envoy.gateways.${token.egress};
          peers = removeAttrs config.idr.mesh.peers [gateway.id];
          host = top.idr-lib.httpHostPort token.issuer;
        in {
          ${token.egress}.egress.hosts = lib.optional (top.idr-lib.mesh.inMesh peers host == false) host;
        })
        egressed);

      # In the workload's network, with its names. The main unit wants each,
      # and they stop when it stops; a restart of the main unit leaves them
      # running.
      idr.mesh.units = lib.optionals mesh units;
      idr.network.units = lib.optionals (!mesh) units;
      systemd.service.wants = lib.optionals (!mesh) services;
      systemd.services = lib.mapAttrs' (name: token:
        lib.nameValuePair (unitOf name) (lib.recursiveUpdate (shared.unit {
            inherit pkgs name token owner;
            systemd = systemdPackage;
            of = owner;
            # The unit stops and starts with the workload, whose followers
            # read the token that the files keep: a new one would restart them
            # once more.
            resume = true;
          }) {
            unitConfig.StopWhenUnneeded = lib.mkIf (!mesh) true;
            # Ready once the files hold a token, or a user is asked for a
            # login: files in /run are gone after a reboot. A down issuer holds
            # a start for a minute, and restarts then take over.
            serviceConfig = {
              Type = "notify";
              TimeoutStartSec = 60;
            };
          }))
      cfg;
      # A program that reads its token once when it starts finds it there.
      systemd.service.after = services;
    }
  ];
}
