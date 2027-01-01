# The Ceph CSI drivers of a cluster, declared on the service that bootstraps
# it. The module gives bootstrap the drivers' waves and offers the other
# services their parts.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib.types) secret settingsSecret;
  drivers = lib.attrValues config.idr.kubernetes-ceph-csi.drivers;
  build = import ./. {
    inherit (top) idr-lib;
    inherit lib;
  };
  packagesOf = package: top.inputs.nixpkgs.legacyPackages.${package.stdenv.hostPlatform.system};
  pkgs = packagesOf systemdPackage;
  label = types.strMatching "[a-z0-9]([-a-z0-9]*[a-z0-9])?";
  flag = default: description:
    mkOption {
      type = types.bool;
      inherit default description;
    };
  output = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
  # What holds derived keys is built for the machine that reads them.
  derived = types.functionTo types.raw;
  client = types.submodule {
    options = {
      name = mkOption {
        type = types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,60}";
        example = "blue-rbd";
        description = "Name of the three CephX clients in Ceph, without their endings `-a`, `-b` and `-c`.";
      };
      key = mkOption {
        type = types.nullOr secret;
        default = null;
        example = lib.literalExpression ''{sopsFile = ./blue-rbd.enc.json; key = "key"; generate.random = {};}'';
        description = "Secret from `generate.random`, of 16 or 32 bytes in hexadecimal, from which IDR derives the keys of the three clients. Its rotation moves the driver to the next client.";
      };
      retainFor = mkOption {
        type = types.ints.positive;
        default = 30 * 86400;
        defaultText = lib.literalExpression "30 * 86400";
        description = "Seconds for which a rotation of `key` keeps the key of the client that it replaces. The mounted volumes have to move to the next client by then, and no routine rotation follows before.";
      };
      keys = mkOption {
        type = types.attrsOf secret;
        default = {};
        example = lib.literalExpression ''lib.genAttrs ["a" "b" "c"] (slot: {sopsFile = ./blue-rbd.enc.json; key = slot;})'';
        description = "The CephX keys of the clients by their ending `a`, `b` and `c`, in place of `key`, for a Ceph cluster that gives out its own.";
      };
      current = mkOption {
        type = types.nullOr (types.enum ["a" "b" "c"]);
        default = null;
        description = "With `keys`, the client in use.";
      };
    };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  options.idr.kubernetes-ceph-csi.drivers = mkOption {
    default = {};
    description = "Ceph CSI drivers of the cluster.";
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: let
      parts = packages:
        build packages {
          inherit (config) driver namespace secretNamespace values client clients secrets snapshots maintenance selectWorkers hostWorkers;
          images = config.images packages;
        };
      own = parts pkgs;
    in {
      options = {
        driver = mkOption ({
            type = types.enum ["rbd" "cephfs"];
            defaultText = lib.literalMD "The attribute name, if it is one of them.";
            description = "Kind of the volumes: RBD gives a workload its own disk, and CephFS gives several Pods a shared filesystem.";
          }
          // lib.optionalAttrs (lib.elem name ["rbd" "cephfs"]) {default = name;});
        namespace = mkOption {
          type = label;
          default = "csi-${config.driver}";
          defaultText = lib.literalExpression ''"csi-''${driver}"'';
          description = "Namespace of the driver, for it alone, and name of its Helm release.";
        };
        secretNamespace = mkOption {
          type = label;
          default = "${config.namespace}-keys";
          defaultText = lib.literalExpression ''"''${namespace}-keys"'';
          description = "Namespace of the driver's Secrets, which `state` declares.";
        };
        values = mkOption {
          inherit (pkgs.formats.json {}) type;
          default = {};
          description = "Values of the driver's [Helm chart](https://ceph.github.io/csi-charts/). Secrets belong in `client`, `clients` and `secrets`.";
        };
        client = mkOption {
          type = types.nullOr client;
          default = null;
          description = "The Ceph client whose current key is in the Secret `client`, which the chart's storage and snapshot classes use by default.";
        };
        clients = mkOption {
          type = types.attrsOf client;
          default = {};
          description = "Further clients as `client`, by the name of their Secret, for operations with their own access to Ceph. Name the Secret in `values`, as in `values.storageClass.controllerExpandSecret`.";
          visible = "shallow";
        };
        secrets = mkOption {
          type = types.attrsOf (types.attrsOf (types.either types.str settingsSecret));
          default = {};
          example = lib.literalExpression ''{client.encryptionPassphrase = {sopsFile = ./encryption.enc.json; key = "passphrase";};}'';
          description = "Further fields of the driver's Secrets, by the Secret's name. Only `userID` and `adminID` can be strings. The rest are secrets.";
        };
        snapshots = flag false "Support volume snapshots. The cluster needs the snapshot CRDs and controller.";
        maintenance = flag false "Let worker drains include the driver's Pods.";
        selectWorkers = flag false "Run the driver only on workers that import its `worker`, which the drain controller labels for it.";
        hostWorkers = flag true "Install the privileged node plugin that workers with `isolation = \"host\"` need.";
        images = mkOption {
          type = types.functionTo (types.attrsOf types.package);
          default = _: {};
          defaultText = lib.literalExpression "pkgs: {}";
          example = lib.literalExpression ''pkgs: {"quay.io/cephcsi/cephcsi:v3.18.2-patched" = pkgs.callPackage ./cephcsi.nix {};}'';
          description = "Archives by reference of images that `values` names in place of the chart's. The function gets the packages of the worker that loads them.";
        };
        worker = output types.deferredModule "Module for the service of every worker that mounts the driver's volumes.";
        capabilities = output (types.listOf types.str) "With `selectWorkers`, the worker capability that the drain controller has to accept.";
        managedInfrastructure = output (types.attrsOf types.raw) "The driver's node plugin for the drain controller's `managedInfrastructure`.";
        state = output derived "Module for a declaration of Kubernetes state. It holds the driver's Secrets and lets the provisioners update the claims in the declared namespaces. Takes the `pkgs` of the publisher's machine, which may have another architecture.";
        infrastructure = output (types.listOf types.raw) "Bootstrap waves of the driver, which the module appends to the service's other infrastructure." // {internal = true;};
        cephClients = output derived "Ceph's `clients` for the Secret `client`, with their keys. Takes the `pkgs` of Ceph's machine, which may have another architecture, and the clients' other settings, as in `cephClients pkgs {meshId = ...; psk = ...; caps = ...;}`.";
        cephClientsFor = output derived "As `cephClients`, for another Secret, which it takes by name after `pkgs`, as in `cephClientsFor pkgs \"expand\" {...}`.";
      };
      config = {
        inherit (own) capabilities managedInfrastructure infrastructure;
        state = packages: (parts packages).state;
        cephClients = packages: (parts packages).cephClients;
        cephClientsFor = packages: (parts packages).cephClientsFor;
        worker = {systemdPackage, ...} @ args: (parts (packagesOf systemdPackage)).worker args;
      };
    }));
  };
  config.idr = {
    kubernetes-bootstrap.infrastructure = lib.mkAfter (lib.concatMap (driver: driver.infrastructure) drivers);
    # Bootstrap reads none of these. Its machine provides them as the owner,
    # which declares how they are generated and who else reads them.
    secrets-used = lib.filter top.idr-lib.isSecret (lib.concatMap (driver:
      lib.concatMap (client: [client.key] ++ lib.attrValues client.keys) (lib.optional (driver.client != null) driver.client ++ lib.attrValues driver.clients)
      ++ lib.concatMap lib.attrValues (lib.attrValues driver.secrets))
    drivers);
  };
}
