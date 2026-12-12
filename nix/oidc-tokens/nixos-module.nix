# Tokens that the machine gets from an OIDC issuer, as a client of its own or
# for a user who confirms it once, each kept current in its files by a service.
# Root's parts of the tokens of the machine's workloads are here too: the
# files' directories and groups, and the units that tell the files' followers.
top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.oidc-tokens;
  shared = import ./token.nix {inherit top lib;};
  part = shared.parts null;
  confidential = lib.filterAttrs (_: token: token.clientSecret != null) cfg;
  proxied = lib.filterAttrs (_: token: token.proxy != null) cfg;
  # Every token of the machine, its own and its workloads', nested services
  # too, by their main units.
  tokens = map (entry: entry // {part = shared.parts entry.owner entry.name;}) (
    lib.mapAttrsToList (name: token: {
      inherit name token;
      owner = null;
    })
    cfg
    ++ top.idr-lib.concatMapServices (unit: service:
      lib.optionals ((service.idr or {}) ? oidc-tokens) (lib.mapAttrsToList (name: token: {
          inherit name token;
          owner = unit;
        })
        service.idr.oidc-tokens))
    config.system.services
  );
  withFiles = lib.filter (entry: entry.token.files != {}) tokens;
  logins = lib.filter (entry: entry.token.grant == "device_code") tokens;
in {
  key = toString ./nixos-module.nix;
  # A workload's tokens are named after its unit.
  imports = [top.self.modules.nixos.systemd];

  options.idr.oidc-tokens = mkOption {
    default = {};
    description = ''
      The machine's OIDC tokens, by name, for what calls without a login at
      each use, as the nix-daemon. A service gets each from its issuer, and
      the next when two thirds of its life have passed.
    '';
    example = lib.literalExpression ''
      {
        ci = {
          issuer = "https://auth.example.com";
          clientId = "ci-1";
          clientSecret = config.idr.secrets.ci-oidc-client;
          files.token.template = "$ACCESS_TOKEN";
        };
      }
    '';
    type = shared.type {
      inherit (config.idr) secrets;
      owner = null;
      extra.proxy = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        description = ''
          A forward proxy's environment, a file of `https_proxy` and the
          like, as a bridge's `proxies` give it: the service reaches the
          issuer through the proxy. A deployment that changes
          it restarts the service.
        '';
      };
    };
  };

  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.telemetry) (let
      followers = entry: ["${entry.part.renewed}.path" "${entry.part.renewed}.service"];
    in {
      idr.telemetry = {
        sources.idr-oidc-tokens = lib.mkIf (cfg != {}) {
          units =
            lib.mapAttrsToList (name: _: "${(part name).unit}.service") cfg
            ++ lib.concatMap followers (lib.filter (entry: entry.owner == null) withFiles);
        };
        helperUnits =
          lib.mapAttrs (_: entries: lib.concatMap followers entries)
          (lib.groupBy (entry: entry.owner) (lib.filter (entry: entry.owner != null) withFiles));
      };
    }))
    # A login survives the root reset.
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf ((config.idr.preset.impermanence.enable or false) && logins != []) {
        ${config.idr.preset.impermanence.persistDir or "/persist"}.directories =
          map (entry: {
            directory = entry.part.state;
            user = "root";
            group = "root";
            mode = "0700";
          })
          logins;
      };
    })
    {
      assertions = shared.assertions cfg;

      idr.secrets = shared.secrets null cfg;
      # Only the token's unit writes the directory, not the files' readers,
      # who pass through it to the files that their group reads.
      systemd.tmpfiles.settings.idr-secrets = lib.listToAttrs (map (entry:
        lib.nameValuePair entry.part.directory (lib.mkForce {
          d = {
            mode = "0771";
            user = "root";
            group = entry.part.writer;
          };
        }))
      withFiles);
      idr.secrets-used = lib.mapAttrsToList (_: token: token.clientSecret) confidential ++ lib.mapAttrsToList (_: token: token.proxy) proxied;
      idr.secrets-restarts =
        lib.mapAttrsToList (name: token: {
          service = (part name).unit;
          target = token.clientSecret.restartTarget;
        })
        confidential
        ++ lib.mapAttrsToList (name: token: {
          service = (part name).unit;
          target = token.proxy.restartTarget;
        })
        proxied;
      users.groups = lib.listToAttrs (lib.concatMap (entry: [
          (lib.nameValuePair entry.part.group {})
          (lib.nameValuePair entry.part.writer {})
        ])
        tokens);

      systemd.services =
        lib.concatMapAttrs (name: token: let
          unit = shared.unit {
            inherit pkgs name token;
            systemd = config.systemd.package;
            owner = null;
            of = "the machine";
            # A restart of the machine's unit, as by hand, gets a new token.
            resume = false;
          };
        in {
          ${(part name).unit} =
            unit
            // {
              wantedBy = ["multi-user.target"];
              wants = ["network-online.target"] ++ unit.wants;
              after = ["network-online.target"] ++ unit.after;
            };
        })
        cfg
        # Root tells the files' followers of each token: it restarts the
        # services listed for the files that began to start before them, as
        # a deployment does for the secrets that it changes, and reloads the
        # files' reload targets, with which the machine generates anew the
        # secrets made from them.
        // lib.listToAttrs (map (entry:
          lib.nameValuePair entry.part.renewed {
            description = "Reload and restart for a new OIDC token ${entry.name}${lib.optionalString (entry.owner != null) " of ${entry.owner}"}";
            path = [config.systemd.package];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = let
                files = lib.attrValues entry.token.files;
              in "${pkgs.writers.writeNu "idr-oidc-renewed" (builtins.readFile ./renewed.nu)} ${pkgs.writers.writeJSON "${entry.part.renewed}.json" {
                files = map (file: file.path) files;
                reload = map (file: file.reloadTarget) files;
                restart = lib.unique (lib.concatMap (file: config.idr.secrets-restarted.${file.restartTarget} or []) files);
              }}";
            };
          })
        withFiles);
      systemd.paths = lib.listToAttrs (map (entry:
        lib.nameValuePair entry.part.renewed {
          wantedBy = ["multi-user.target"];
          pathConfig.PathChanged = "${entry.part.directory}/.renewed";
        })
      withFiles);
    }
  ];
}
