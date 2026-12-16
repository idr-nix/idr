top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    app = version:
      pkgs.dockerTools.buildImage {
        name = "idr.invalid/cabinet";
        config.Entrypoint = [
          (pkgs.writeScript "serve" ''
            #!${busybox} sh
            # The kernel drops the lock with the process, also in a crash.
            exec 9>/state/lock
            ${busybox} flock -n 9 || { echo overlap >> /state/overlap; exit 1; }
            # Longer than the second that kubelet gives an orphaned Pod.
            trap '${busybox} sleep 3; echo clean >> /state/log; exit 0' TERM
            ${busybox} httpd -f -p 127.0.0.1:8080 -h ${pkgs.writeTextDir "index.html" "ready-${version}"} 9>&- &
            wait
          '')
        ];
      };
    busybox = "${pkgs.busybox}/bin/busybox";
    ref = image: "${image.imageName}:${image.imageTag}";
    first = app "v1";
    second = app "v2";
    container = image: {
      image = ref image;
      imagePullPolicy = "Never";
      securityContext = {
        allowPrivilegeEscalation = false;
        capabilities.drop = ["ALL"];
      };
    };
    pod = tokenVolume: image: {
      spec = {
        hostNetwork = true;
        dnsPolicy = "Default";
        terminationGracePeriodSeconds = 10;
        volumes = [
          {
            name = "state";
            hostPath = {
              path = "/var/lib/idr-local-data/cabinet";
              type = "Directory";
            };
          }
          # Declaring the volume without mounting it must not restart this Pod on rotation.
          tokenVolume
        ];
        containers = [
          (container image
            // {
              name = "web";
              volumeMounts = [
                {
                  name = "state";
                  mountPath = "/state";
                }
              ];
            })
        ];
      };
    };
    token = tokenVolume: {
      spec = {
        hostNetwork = true;
        dnsPolicy = "Default";
        terminationGracePeriodSeconds = 1;
        volumes = [tokenVolume];
        containers = [
          (lib.recursiveUpdate (container first) {
            name = "token";
            command = [busybox "httpd" "-f" "-p" "127.0.0.1:8081" "-h" "/srv"];
            securityContext.runAsUser = 65532;
            volumeMounts = [
              {
                name = "token";
                mountPath = "/srv/token";
                readOnly = true;
              }
            ];
          })
        ];
      };
    };
  in {
    checks.kubelet-local = pkgs.testers.runNixOSTest {
      name = "kubelet-local";
      imports = [top.self.modules.nixosTest.sops-key];
      nodes.machine = {config, ...}: {
        imports = with top.self.modules.nixos; [sops secrets systemd network kubelet containerd containerd-images];
        virtualisation.memorySize = 2048;
        virtualisation.cores = 2;
        networking.nftables.enable = true;
        environment.systemPackages = with pkgs; [cri-tools containerd curl iproute2 util-linux nftables dig];
        environment.etc."box".source = "${pkgs.busybox}/bin/busybox";
        system.services.cabinet = service: let
          has = tag: lib.elem tag config.system.nixos.tags;
          tokenVolume = {
            name = "token";
            hostPath = {
              inherit (service.config.idr.local-pods.secrets.token) path;
              type = "File";
            };
          };
        in {
          imports = [top.self.modules.service.local-pods];
          idr.local-pods = {
            images = {${ref first} = first;} // lib.optionalAttrs (has "update") {${ref second} = second;};
            secrets.token = {
              source = {
                sopsFile =
                  if has "rotated"
                  then ../../testing/fixtures/runtime-secrets/updated.enc.json
                  else ../../testing/fixtures/runtime-secrets/initial.enc.json;
                key = "api_token";
              };
              user = 65532;
            };
            pods = lib.optionalAttrs (!has "empty") {
              status = pod tokenVolume (
                if has "update"
                then second
                else first
              );
              token = token tokenVolume;
            };
          };
        };
        # A kubelet with Pod ranges of its own, as of a host mode worker.
        system.services.ranged = {
          imports = [top.self.modules.service.local-pods];
          idr.kubelet = {
            podRanges = {
              directory = toString (pkgs.linkFarm "ranges" (lib.mapAttrs pkgs.writeText {
                subuid = "kubelet:1048576:7208960\n";
                subgid = "kubelet:1048576:7208960\n";
                passwd = "root:x:0:0::/root:/bin/sh\nkubelet:x:65534:65534::/:/bin/sh\n";
              }));
              expose = ["${pkgs.coreutils}/bin/true"];
            };
            settings.logging.verbosity = 5;
            settings.makeIPTablesUtilChains = false;
          };
        };
        specialisation = {
          update.configuration.system.nixos.tags = ["update"];
          rotated.configuration.system.nixos.tags = ["rotated"];
          empty.configuration.system.nixos.tags = ["empty"];
          changed.configuration.system.services.cabinet.idr.kubelet.settings = {
            podLogsDir = "/var/log/cabinet-changed";
            cpuManagerPolicy = "static";
            reservedSystemCPUs = "0";
          };
        };
      };
      testScript = builtins.readFile ./local.py;
    };
  };
}
