top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  k = top.idr-lib.kubernetes;
  api = config.idr.kube-apiserver;
  cfg = api.nodeAuthorities;
  unit = config.systemd.unitName;
  directory = "${unit}-authorities";
  name = k.nodeAuthorityName;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-kubernetes-control-plane;
  mesh = config.idr.mesh;
  serving = "/run/${directory}/serving.pem";
  systemctl = "${systemdPackage}/bin/systemctl";
  # client-go checks the CA file only on ordinary requests at five-minute
  # intervals. Upgrades such as exec can keep using the old CA indefinitely.
  refresh = pkgs.writers.writeNu "refresh-kubelet-trust" ''
    def main [unit: string, bundle: path] {
      if not ("/run/current-serving" | path exists) { return }
      if (open --raw /run/current-serving) == (open --raw $bundle) { return }
      ^${systemctl} try-restart $unit
    }
  '';
  declaration =
    pkgs.runCommand "node-authorities.json" {
      nativeBuildInputs = [pkgs.jq pkgs.openssl];
      client = cfg.client;
      serving = cfg.serving;
    } ''
      for bundle in "$client" "$serving"; do
        openssl crl2pkcs7 -nocrl -certfile "$bundle" | openssl pkcs7 -print_certs | openssl x509 -noout
      done
      jq -n --rawfile client "$client" --rawfile serving "$serving" \
        '{version: 1, client: $client, serving: $serving, graceSeconds: ${toString cfg.grace}}' > "$out"
    '';
  settings = pkgs.writers.writeJSON "node-authorities-${unit}.json" {
    own = "${declaration}";
    stored = "/run/idr-mesh/shared/${mesh.id}/${name}.json";
    bundles = {
      client = "${api.clientCAFile}";
      serving = "${api.kubelet.caFile}";
    };
    directory = "/run/${directory}";
  };
in {
  options.idr.kube-apiserver.nodeAuthorities = lib.mkOption {
    type = lib.types.nullOr k.types.nodeAuthorities;
    default = null;
    description = "Worker authorities to publish and follow on all API servers of this mesh service. The newest declaration replaces the worker part of both trust bundles.";
  };

  config = lib.mkIf (cfg != null) (lib.mkMerge [
    {
      assertions = [
        {
          assertion = mesh.enable or false;
          message = "Set a mesh ID for API server ${unit} to share nodeAuthorities.";
        }
      ];
      idr.kube-apiserver.kubelet.caFile = lib.mkDefault cfg.serving;
    }
    (lib.optionalAttrs (options ? idr.mesh) {
      idr.mesh.declarations.${name} = {
        file = declaration;
        share = true;
      };
      idr.mesh.units = ["authorities"];
      idr.mesh.rolling.enable = true;
      idr.mesh.rolling.maxConcurrency = lib.mkDefault 1;
      systemd.service = {
        wants = ["${directory}.service"];
        after = ["${directory}.service"];
        # systemd puts a DynamicUser's preserved directory under /run/private.
        serviceConfig.BindReadOnlyPaths = ["/run/${directory}:/run/worker-trust"];
        serviceConfig.LoadCredential = ["idr-kubelet-ca:${serving}"];
        serviceConfig.ExecStartPost = lib.mkAfter ["+${systemctl} --no-block start ${unit}-refresh.service"];
      };
      systemd.paths.refresh = {
        wantedBy = ["paths.target"];
        pathConfig.PathChanged = serving;
      };
      systemd.services.refresh = {
        description = "Apply a change of kubelet HTTPS authorities to ${unit}";
        after = ["${unit}.service"];
        serviceConfig = top.idr-lib.hardening.service {
          Type = "exec";
          DynamicUser = false;
          PrivateNetwork = true;
          BindReadOnlyPaths = ["-/run/credentials/${unit}.service/idr-kubelet-ca:/run/current-serving"];
          RestrictAddressFamilies = ["AF_UNIX"];
          ExecStart = "${refresh} ${unit}.service ${serving}";
          Restart = "on-failure";
          RestartSec = "10s";
        };
      };
      systemd.services.authorities = {
        description = "Follow the worker authorities of ${unit}";
        wantedBy = ["multi-user.target"];
        stopIfChanged = false;
        serviceConfig = top.idr-lib.hardening.service {
          Type = "exec";
          RuntimeDirectory = directory;
          RuntimeDirectoryPreserve = true;
          RuntimeDirectoryMode = "0755";
          ExecStartPre = ["${program} authorities settle ${settings}"];
          ExecStart = "${program} authorities follow ${settings}";
          Restart = "always";
          RestartSec = "5s";
          RestrictAddressFamilies = ["AF_UNIX"];
        };
      };
      idr.telemetry = {
        metrics.authorities = {
          format = "prometheus";
          file = "/run/${directory}/metrics.prom";
        };
        alerts.idr-kubernetes-control-plane.rules.IdrKubernetesNodeAuthoritiesDiffer = lib.mapAttrsRecursive (_: lib.mkDefault) {
          expr = ''idr_kubernetes_node_authorities_deployed{source="${unit}"} == 0'';
          for = "1d";
          annotations.summary = "{{ $labels.source }} on {{ $labels.machine }} has followed worker authorities different from its deployment for a day.";
        };
      };
    })
  ]);
}
