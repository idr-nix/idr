top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  cfg = config.idr.local-pods;
  kl = config.idr.kubelet;
  rt = config.services.runtime.idr.containerd;
  sources = lib.mapAttrsToList (_: secret: secret.source) cfg.secrets;
  secretsDirectory = "/run/idr-local-secrets/${unit}";
  # Without declared Pods, the start of kubelet has stopped all of them and
  # starts none. The runtime's own check then looks for remaining work.
  admission =
    if cfg.pods == {}
    then "${pkgs.coreutils}/bin/true"
    else
      pkgs.writers.writeNu "refuse-local-pods" ''
        error make {msg: "Deploy idr.local-pods.pods = {} for ${unit} first, which stops its Pods, and then this change. Or deploy this change with --boot and reboot."}
      '';
  manifests = pkgs.linkFarm "local-pods-${unit}" (lib.mapAttrsToList (name: pod: {
      name = "${name}.json";
      path = pkgs.writeText "${name}.json" (builtins.toJSON (lib.recursiveUpdate {
          apiVersion = "v1";
          kind = "Pod";
          metadata = {inherit name;};
        }
        pod));
    })
    cfg.pods);
  # Another version of kubelet can derive other UIDs from the same manifest.
  validator = pkgs.callPackage ./manifests {kubernetes = kl.package;};
  validation = pkgs.writeText "local-pods-${unit}.json" (builtins.toJSON {
    node = unit;
    inherit source;
    images = lib.attrNames cfg.images;
    secrets = lib.mapAttrs' (_: secret: lib.nameValuePair secret.path secret.user) cfg.secrets;
    featureGates = lib.filterAttrs (_: value: value != null) (kl.settings.featureGates or {});
  });
  # Kubelet reads every file in the directory of the manifests.
  checked = pkgs.runCommand "validated-pods-${unit}" {} ''
    mkdir -p "$out/manifests"
    ${lib.getExe validator} ${validation} ${manifests} > "$out/plan.json"
    cp -r ${manifests}/. "$out/manifests/"
  '';
  replace = pkgs.writers.writeNu "replace-local-pods" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.cri-tools pkgs.coreutils pkgs.diffutils])];
  } (builtins.readFile ./replace.nu);
  replacement = pkgs.writeText "replace-local-pods-${unit}.json" (builtins.toJSON {
    endpoint = "unix://${rt.paths.socket}";
    plan = "${checked}/plan.json";
    directory = secretsDirectory;
    secrets =
      lib.mapAttrsToList (name: secret: {
        inherit name;
        inherit (secret) path user;
        source = toString secret.source.path;
      })
      cfg.secrets;
  });
  source = "/run/idr-kubelet/${unit}/manifests";
in {
  key = toString ./local-pods.nix;
  _class = "service";
  imports = [top.self.modules.service.kubelet];
  options.idr.local-pods = {
    images = mkOption {
      type = types.attrsOf types.package;
      default = {};
      description = "Portable local archives by immutable image reference.";
    };
    pods = mkOption {
      type = types.attrsOf (types.attrsOf (pkgs.formats.json {}).type);
      default = {};
      description = "Public v1 static Pods keyed by metadata.name. An empty set withdraws all local Pods.";
    };
    secrets = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          source = mkOption {
            type = top.idr-lib.types.secret;
            description = "The secret. A changed value restarts the Pods that mount it.";
          };
          user = mkOption {
            type = types.ints.unsigned;
            default = 0;
            description = "Numeric user of the container that may read the file. No other user can, except root.";
          };
          path = mkOption {
            type = types.str;
            readOnly = true;
            default = "${secretsDirectory}/${name}";
            defaultText = lib.literalExpression ''"/run/idr-local-secrets/<service>/<name>"'';
            description = "File on the machine for a hostPath volume of type File in the Pod.";
          };
        };
      }));
      default = {};
      description = "Secrets that the Pods can mount as read-only files.";
    };
  };
  config = {
    assertions = [
      {
        assertion =
          builtins.match "[a-z0-9]([a-z0-9-]*[a-z0-9])?" unit
          != null
          && lib.all (n: builtins.match "[a-z0-9][a-z0-9.-]*" n != null) (lib.attrNames cfg.pods ++ lib.attrNames cfg.secrets);
        message = "Use a DNS label for the local-pods service and DNS names for its Pods and secrets.";
      }
      {
        assertion =
          kl.settings.staticPodPath
          == source
          && kl.nodeName == unit
          && kl.settings.containerRuntimeEndpoint == "unix://${rt.paths.socket}"
          && kl.settings.imageServiceEndpoint == rt.imageServiceEndpoint
          && !rt.nixSnapshotter.enable;
        message = "Keep local Pods on their own file source, identity, runtime and portable images.";
      }
    ];
    idr.network.join = unit;
    idr.secrets-used = sources;
    idr.secrets-restarts = lib.unique (map (source: source.restartTarget) sources);
    idr.drain.check = [admission];
    idr.telemetry.alerts.idr-local-pods = {
      language = "logql";
      rules.IdrLocalPodPreparationCost = lib.mapAttrsRecursive (_: lib.mkDefault) {
        expr = ''sum by (machine, source) (count_over_time({source="${unit}"} |= "idr-local-pods" | json | event="idr-local-pods" | seconds > 60 or cpu > 5 | __error__="" [5m])) > 0'';
        annotations.summary = "Preparing local Pods for {{ $labels.source }} on {{ $labels.machine }} took over a minute or used over five CPU seconds.";
      };
    };
    idr.kubelet = {
      credentials = null;
      nodeName = unit;
      nodeIPs = [config.idr.network.localAddresses.ipv6];
      settings = {
        staticPodPath = source;
        containerRuntimeEndpoint = "unix://${rt.paths.socket}";
        inherit (rt) imageServiceEndpoint;
        resolvConf = "";
        failSwapOn = lib.mkDefault false;
      };
    };
    services.runtime = {
      imports = with top.self.modules.service; [containerd containerd-images];
      idr.network.join = unit;
      idr.slice = {
        enable = true;
        inherit (config.idr.slice) name;
      };
      idr.containerd = {
        cri.enable = true;
        images."k8s.io" = cfg.images;
        admissionCheck = [admission];
      };
      idr.sharedMounts = kl.runtimeMounts;
      idr.drain.triggers = kl.drainTriggers;
    };
    systemd.service = {
      wants = [rt.imagesReadyUnit];
      after = [rt.imagesReadyUnit "systemd-tmpfiles-setup.service"];
      unitConfig.RequiresMountsFor = ["/var/lib/idr-local-data/${unit}"];
      serviceConfig = {
        BindReadOnlyPaths = ["${checked}/manifests:${source}"];
        # With an image missing, the previous Pods keep running.
        ExecStartPre = lib.mkBefore [
          "${systemdPackage}/bin/systemctl is-active --quiet ${rt.imagesReadyUnit}"
          "${replace} ${replacement}"
        ];
        # Replaced Pods may use their whole grace period.
        TimeoutStartSec = lib.mkDefault "1h";
      };
    };
  };
}
