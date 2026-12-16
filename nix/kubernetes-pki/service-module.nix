top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top) idr-lib;
  k = idr-lib.kubernetes;
  serving = import ./serving.nix {inherit lib idr-lib;};
  cfg = config.idr.kubelet-serving-approver;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-kubelet-serving-approver;
  secrets = k.apiSecrets cfg.api;
  inventory = pkgs.writeTextFile {
    name = "kubelet-serving-inventory.json";
    text = builtins.toJSON (serving.inventory cfg.nodes cfg.enrollment);
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${program} "$target"
    '';
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.preset (k.needs [cfg.api.server] [])];

  options.idr.kubelet-serving-approver = {
    api = mkOption {
      type = k.types.api;
      description = "API connection with a dedicated approver client certificate or token file.";
    };
    enrollment = mkOption {
      default = null;
      description = "Enable exact kubelet client and DNS-only serving approval from a trusted enrollment registry.";
      type = types.nullOr (types.submodule {
        options = {
          cluster = mkOption {
            type = types.nonEmptyStr;
            description = "Cluster identity in the enrollment records.";
          };
          namespace = mkOption {
            type = types.nonEmptyStr;
            description = "Dedicated namespace of the registrar's v2 registry.";
          };
          configMap = mkOption {
            type = types.nonEmptyStr;
            description = "Immutable registry header ConfigMap and prefix of worker and claim records.";
          };
          bootstrapNamespace = mkOption {
            type = types.nonEmptyStr;
            description = "Dedicated namespace of the per-node bootstrap ServiceAccounts.";
          };
        };
      });
    };
    roleName = mkOption {
      type = serving.roleNameType;
      default = serving.roleName;
      description = "ClusterRole that grants approval and identifies the active serving inventory.";
    };
    nodes = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          nodeIPs = mkOption {
            type = types.nonEmptyListOf types.nonEmptyStr;
            description = "Exact IP addresses in the node's serving request.";
          };
          dnsNames = mkOption {
            type = types.nullOr (types.listOf types.nonEmptyStr);
            default = null;
            description = "Exact DNS SANs requested by kubelet, which may differ from the Node name. Null selects the Node name alone or none for an IP name.";
          };
        };
      });
      default = {};
      description = "Static IP serving identities by node name, disjoint from the enrollment registry.";
    };
    users = mkOption {
      type = types.nonEmptyListOf types.nonEmptyStr;
      description = "Dedicated API client usernames for the generated grants, more than one while the approver's user changes.";
    };
    resources = mkOption {
      type = types.listOf types.raw;
      readOnly = true;
      description = "Grants and inventory digest for the cluster's privileged resource writer.";
    };
  };

  config = {
    assertions = [
      {
        assertion = secrets != [];
        message = "The kubelet approver needs its own API client certificate or tokenFile.";
      }
    ];
    idr.secrets-used = secrets;
    idr.kubelet-serving-approver.resources = serving.resources {inherit (cfg) nodes enrollment roleName users;};
    process.argv = [program (toString inventory) (toString (k.kubeconfigFile pkgs cfg.api)) cfg.roleName];
    systemd.service.serviceConfig = {
      SupplementaryGroups = lib.unique (map (secret: secret.group) secrets);
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };
}
