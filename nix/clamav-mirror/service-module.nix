top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types mkIf;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  inherit (config.idr) mesh;
  cfg = config.idr.clamav-mirror;
  unit = config.systemd.unitName;
  instance = "clam-mirror-${top.idr-lib.shortHash 16 unit}";
  state = "/var/lib/${instance}";
  directory = "${state}/db";
  clients = lib.attrValues cfg.clients;
  inherit (cfg) port;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.nginx
    (lib.modules.importApply ../mesh/service-module.nix top)
    (lib.modules.importApply ../clamav/feed.nix {
      inherit top;
      mirror = {inherit instance directory;};
    })
    (lib.modules.importApply ./telemetry.nix {inherit state pkgs;})
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.clamav-mirror = {
    package = lib.mkPackageOption pkgs "clamav" {};
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 8080;
      description = "HTTP port for database downloads inside the private namespace.";
    };
    clients = mkOption {
      default = {};
      description = "Mesh scanners allowed to download databases.";
      type = types.attrsOf (types.submodule ({name, ...}: let
        client = cfg.clients.${name};
      in {
        options = {
          meshId = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            description = "Mesh ID shared by the scanner replicas.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "WireGuard preshared key shared with these scanners.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Module for the scanner's mesh peer and FreshClam PrivateMirror.";
          };
        };
        config.module = {config, ...}:
          assert lib.assertMsg mesh.enable "Enable the mesh on ClamAV mirror ${unit} to import client ${name}."; {
            _class = "service";
            key = "${toString ./service-module.nix}#${mesh.id}#${name}";
            imports = [mesh.peers.${client.meshId}.module];
            assertions = [
              {
                assertion = config.idr.mesh.enable && config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
                message = "Use the scanner mesh ID and cluster declared for ClamAV mirror client ${name}.";
              }
            ];
            idr.clamav.feed.settings = {
              PrivateMirror = "http://${mesh.id}.mesh:${toString port}";
              ScriptedUpdates = false;
            };
          };
      }));
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give ClamAV mirror ${unit} a mesh ID or join a private network namespace.";
      }
      {
        assertion = clients == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) clients);
        message = "ClamAV mirror ${unit} needs a mesh ID distinct from its scanners.";
      }
      {
        assertion = (config.idr.dataDirs.default.path or null) != null;
        message = "Keep ClamAV mirror ${unit}'s signature databases in idr.dataDirs.default.path.";
      }
    ];

    idr.secrets-used = map (client: client.psk) clients;
    idr.mesh = mkIf mesh.enable {
      healthChecks.mirror.tcp = {inherit port;};
      peers = lib.mkMerge (map (client: {
          ${client.meshId} = {
            inherit (client) psk;
            inbound.clamav-mirror = {
              proto = "tcp";
              inherit port;
            };
          };
        })
        clients);
    };

    # FreshClam checks new databases before renaming them into this
    # directory. Keep its working files and local state out of HTTP.
    idr.nginx.settings.http.server.mirror = {
      listen = "[::]:${toString port} ipv6only=off";
      location = {
        "~ ^/[a-zA-Z0-9_][a-zA-Z0-9_-]*[.](cvd|cld)([.]sign)?$" = {
          root = directory;
          default_type = "application/octet-stream";
          disable_symlinks = "on from=$document_root";
        };
        "/".return = 404;
      };
    };
    systemd.service.serviceConfig = {
      User = instance;
      StateDirectory = "${instance}::ro";
      StateDirectoryMode = "0700";
      AmbientCapabilities = lib.mkForce (lib.optional (port < 1024) "CAP_NET_BIND_SERVICE");
      ExecStartPre = lib.mkBefore ["${pkgs.coreutils}/bin/test -f ${state}/databases.json"];
    };
  };
}
