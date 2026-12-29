{
  top,
  name,
  valkey,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  client = config.idr.valkey-client.${name};
  cfg = client.primaryProxy;
  key = top.idr-lib.shortHash 16 "${config.systemd.unitName}/${name}";
  helper = "valkey-proxy-${key}";
  unit = "${config.systemd.unitName}-${helper}.service";
  directory = "/run/idr-valkey-${key}";
  path = secret:
    if secret == null
    then null
    else secret.path;
  settings = pkgs.writeText "valkey-proxy.json" (builtins.toJSON {
    version = 1;
    inherit (client) host port user;
    inherit (cfg) socketPath maxConnections;
    listenPort = cfg.port;
    password = path client.password;
    localPassword = path cfg.localPassword;
    sentinel =
      if client.sentinel == null
      then null
      else client.sentinel // {inherit (valkey) voters quorum;};
  });
  credentials = lib.filter (s: s != null) [client.password cfg.localPassword];
  targets = lib.unique (map (s: s.reloadTarget) credentials);
  proxies = map (c: c.primaryProxy) (lib.attrValues config.idr.valkey-client);
  executable = lib.getExe (pkgs.callPackage ./proxy {});
in {
  _class = "service";
  key = "${toString ./primary-proxy.nix}#${name}";
  config = lib.mkMerge [
    {idr.valkey-client.${name}.primaryProxy.socketPath = "${directory}/valkey.sock";}
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = !client.cluster && client.port != null;
          message = "Valkey primaryProxy for ${name} needs a plaintext port on a single server or a Sentinel deployment.";
        }
        {
          assertion = cfg.port == null || (!lib.elem config.idr.network.namespace ["root" "physical"] && cfg.port > 0 && (config.idr.mesh.enable || cfg.port != client.port) && lib.count (p: p.enable && p.port == cfg.port) proxies == 1);
          message = "Valkey primaryProxy for ${name} needs its own TCP port in a private network namespace.";
        }
      ];

      idr.secrets-used = lib.optional (cfg.localPassword != null) cfg.localPassword;
      idr.sharedMounts.${helper} = {
        source = directory;
        create.enable = true;
        units.${helper} = {};
      };
      idr.mesh.units = lib.optional config.idr.mesh.enable helper;
      idr.network.units = lib.optional (!config.idr.mesh.enable) helper;
      systemd.service = {
        wants = [unit];
        after = [unit];
      };
      systemd.services.${helper} = {
        description = "Local Valkey primary for ${name}";
        after = targets;
        wants = targets;
        serviceConfig = {
          Type = "notify";
          DynamicUser = true;
          ExecStart = "${executable} ${settings}";
          SupplementaryGroups = lib.unique (map (s: s.group) credentials);
          Restart = "always";
          RestartSec = "2s";
          UMask = "0007";
        };
      };
    })
  ];
}
