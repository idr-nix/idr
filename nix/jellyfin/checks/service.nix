top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.jellyfin = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      common = import ../../ceph/checks/common.nix {inherit top lib;};
      id = "777777777777";
      psk = meshFixture.secret "psk";
      password = "fixture-jellyfin-password";
      # The space and the percent sign exercise the escaping in the unit.
      films = "/srv/Films 100%";
      fixture =
        pkgs.runCommand "jellyfin-check-films" {
          nativeBuildInputs = [pkgs.ffmpeg-headless];
        } ''
          mkdir -p "$out/Testcard (2024)"
          ffmpeg -nostdin -loglevel error \
            -f lavfi -i testsrc2=size=320x180:rate=24:duration=5 \
            -c:v mpeg4 "$out/Testcard (2024)/Testcard (2024).mp4"
        '';
      storage = {
        # Jellyfin refuses to start with less than 2 GiB free on the image,
        # and each OSD can hold a full copy of it.
        virtualisation.emptyDiskImages = lib.mkForce [6144 6144];
        virtualisation.cores = lib.mkForce 4;
        system.services = {
          ceph = {
            imports = [common.rbdFixture.ceph];
            idr.ceph.cluster.rbd.rbd.images.disk.size = lib.mkForce "4G";
          };
          app.idr.mesh.peers.${id}.psk = psk;
        };
      };
      candidate = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        users.groups.media.gid = 15104;
        users.users.media = {
          isSystemUser = true;
          uid = 15104;
          group = "media";
        };
        # Jellyfin's user owns the directory, so that only the mount can
        # refuse its writes.
        systemd.tmpfiles.rules = [
          ''C "${lib.replaceStrings ["%"] ["%%"] films}" 0755 media media - ${fixture}''
        ];
        system.services.media = {config, ...}: {
          imports = [top.self.modules.service.jellyfin];
          idr.mesh = {
            inherit id;
            peers.${meshFixture.instances.alpha.id} = {
              inherit psk;
              inbound.client = {
                proto = "tcp";
                port = 8096;
              };
            };
          };
          services.storage = {
            imports = [nodes.alpha.system.services.ceph.idr.ceph.clients.app.module];
            idr.mesh.id = common.rbdFixture.clientId;
          };
          idr.secrets.admin-password.exec = "printf %s '${password}'";
          idr.jellyfin = {
            admin = {
              name = "admin";
              password = config.idr.secrets.admin-password;
            };
            media.films.path = films;
            libraries.Films = {
              collectionType = "movies";
              paths = [films];
              # The machines have no Internet to fetch metadata from.
              options.TypeOptions = [
                {
                  Type = "Movie";
                  MetadataFetchers = [];
                  ImageFetchers = [];
                }
              ];
            };
            ha = {
              user = "media";
              client = "app";
              image = "rbd/disk";
            };
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "jellyfin";
      nodes = lib.genAttrs ["alpha" "beta" "gamma"] (name: {
        imports = [
          (common.machine name)
          (
            if name == "alpha"
            then storage
            else candidate
          )
        ];
        virtualisation.memorySize = lib.mkOverride 40 4096;
      });
      testScript =
        meshFixture.script
        + ''
          from shlex import quote

          url = "http://${id}.mesh:8096"
          clip = quote("${fixture}/Testcard (2024)/Testcard (2024).mp4")
          curl = "curl --noproxy '*' -sS --max-time 15 "
          mounted = "mountpoint -q /srv/jellyfin-media"
          running = "systemctl is-active media.service"

          def wait_ready():
              alpha.wait_until_succeeds(
                  inside(curl + f"-f {url}/health") + " | grep -x Healthy && "
                  + inside(curl + f"-f {url}/System/Info/Public") + " | jq -e .StartupWizardCompleted",
                  timeout=${toString nodes.beta.system.services.media.idr.mesh.singleton.healthTimeoutSeconds},
              )

          def api(path, token=None, options=""):
              value = 'MediaBrowser Client="check", Device="alpha", DeviceId="check-alpha", Version="1.0"'
              if token:
                  value += f', Token="{token}"'
              header = "-H " + quote(f"Authorization: {value}") + " "
              return inside(curl + "--fail-with-body " + header + options + quote(url + path))

          def call(path, token=None, body=None):
              """Sends a GET, or a POST if there is a body."""
              options = "" if body is None else f"--json {quote(json.dumps(body))} "
              return json.loads(alpha.succeed(api(path, token, options)))

          def login():
              return call("/Users/AuthenticateByName", body={"Username": "admin", "Pw": "${password}"})["AccessToken"]

          def server_id():
              return call("/System/Info/Public")["Id"]

          def films(token, query=""):
              return call(f"/Items?recursive=true&includeItemTypes=Movie{query}", token)["Items"]

          def favorites(token):
              return [film["Id"] for film in films(token, "&isFavorite=true")]

          def check_playback(token, item):
              alpha.succeed(
                  api(f"/Items/{item}/File", token) + f" | cmp - {clip}",
                  api(f"/Videos/{item}/stream?static=true", token, "--range 1000-5095 ")
                  + f" | cmp --bytes=4096 --ignore-initial=0:1000 - {clip}",
              )

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.succeed("systemctl start app ceph", "systemctl restart idr-mesh-declare@ceph")

          with subtest("one candidate serves the declared administrator and library"):
              wait_ready()
              owner, = [m for m in (beta, gamma) if m.execute(mounted)[0] == 0]
              standby = gamma if owner == beta else beta
              standby.fail(running)
              server = server_id()
              token = login()
              # The duration appears once the scan has probed the file.
              retry(lambda _: any(film.get("RunTimeTicks") for film in films(token)), 90)
              found, = films(token)
              assert found["ProductionYear"] == 2024, found
              item = found["Id"]

          with subtest("a signed-in user plays the film and marks it as a favorite"):
              for path in ("/Items", f"/Items/{item}/File", "/Startup/Configuration"):
                  status = alpha.succeed(inside(curl + "-o /dev/null -w '%{http_code}' " + quote(url + path)))
                  assert status in ("401", "403"), f"anonymous {path}: {status}"
              check_playback(token, item)
              assert favorites(token) == []
              call(f"/UserFavoriteItems/{item}", token, {})
              assert favorites(token) == [item]

          with subtest("the service cannot change its media and exposes metrics"):
              probe = quote("${films}/probe")
              write = f"setpriv --reuid=media --regid=media --clear-groups touch {probe}"
              owner.succeed(write, f"rm {probe}")
              result, output = owner.execute(inside(write, "media") + " 2>&1")
              assert result != 0 and "Read-only file system" in output, output
              metrics = owner.succeed(inside(curl + "-f http://localhost:8096/metrics", "media"))
              for metric in ("http_requests_received_total", "process_cpu_seconds_total"):
                  assert f"\n{metric}" in metrics, f"no samples of {metric}"

          with subtest("the other candidate continues with the same server and user data"):
              owner.crash()
              wait_ready()
              standby.succeed(mounted, running)
              assert server_id() == server
              assert favorites(token) == [item]
              check_playback(token, item)
              new_token = login()

          with subtest("the returning machine stays off the volume"):
              owner.start()
              owner.wait_for_unit("idr-mesh-netns@media.service")
              owner.wait_for_unit("multi-user.target")
              wait_mesh_idle(owner, "media")
              owner.fail(mounted, running)
              standby.succeed(mounted, running)
              assert favorites(new_token) == [item]
        '';
    });
  };
}
