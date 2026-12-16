top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.containerd-images-shared = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (config.node) pkgs;
      box = "${pkgs.busybox}/bin/busybox";
      payload = color: pkgs.writeTextDir "share/color" color;
      image = color:
        top.self.containerdImages.buildImage pkgs {
          config.Entrypoint = [box "sleep" "600"];
          copyToRoot = [(payload color)];
        };
      remote = image "remote";
      red = image "red";
      tag = "127.0.0.1:5000/test/app:v1";
      unsigned = image "unsigned";
      key = "image-test-1:1/icU6Hlts+rG2LxnM8NoIMcrLWAzdCgJEOLjewE8DxGQKUPC9+LF07Ci6sEjhQP2G50TfF9TkQFBwwVRW5FXw==";
      rt = config.nodes.machine.system.services.worker.idr.containerd;
      peer = config.nodes.machine.system.services.peer.idr.containerd;
    in {
      name = "containerd-images-shared";
      imports = [top.self.modules.nixosTest.nix-store];
      nodes.machine = {config, ...}: let
        next = lib.elem "next" config.system.nixos.tags;
        rotated = next || lib.elem "rotated" config.system.nixos.tags;
        offline = lib.elem "offline" config.system.nixos.tags;
        runtime = with top.self.modules.service; [containerd containerd-images];
      in {
        imports = with top.self.modules.nixos; [sops secrets systemd mesh containerd containerd-images];
        virtualisation.memorySize = 2048;
        virtualisation.additionalPaths = [remote unsigned];
        environment.systemPackages = [pkgs.containerd pkgs.cri-tools pkgs.skopeo];
        nix.settings.experimental-features = ["nix-command"];
        services.dockerRegistry.enable = true;
        environment.etc."oci.tar.gz".source = pkgs.dockerTools.buildImage {
          name = "local.test/registry";
          config.Entrypoint = [box "sleep" "600"];
          config.Env = ["VIA=registry"];
        };
        system.services.worker = {
          imports = runtime;
          systemd.service.wantedBy = [];
          idr.containerd = {
            cri.enable = true;
            nixSnapshotter = {
              enable = true;
              cache = lib.mkIf (!offline) {
                url =
                  if rotated
                  then "http://127.0.0.1:5001"
                  else "http://127.0.0.1:5002";
                publicKeys = ["image-test-1:RkClDwvfixdOwourBI4UD9hudE3xfU5EBQcMFUVuRV8="];
                netrcFile.path = "/run/test-reader/netrc";
              };
              images."k8s.io" =
                if next
                then {"local.test/store:blue" = image "blue";}
                else {"local.test/store:red" = red;};
            };
            registries."127.0.0.1:5000" = lib.mkIf (!offline) {
              server = "http://127.0.0.1:5000";
              capabilities = ["pull" "resolve"];
            };
            # Registry pulls use overlayfs even for the shared handler.
            # Nix preloads and the image proxy still need transfer to unpack nix.
            settings.plugins."io.containerd.cri.v1.images" = {
              snapshotter = "overlayfs";
              runtime_platforms.shared.snapshotter = "overlayfs";
            };
            settings.plugins."io.containerd.cri.v1.runtime".containerd.runtimes = {
              shared = {
                runtime_type = "io.containerd.runc.v2";
                snapshotter = "nix";
                options.SystemdCgroup = true;
              };
            };
            images."k8s.io".${tag} = pkgs.dockerTools.buildImage {
              name = "local.test/portable";
              config.Entrypoint = [box "sleep" "600"];
            };
          };
        };
        system.services.peer = {
          imports = runtime;
          idr.containerd.nixSnapshotter = {
            enable = true;
            images.jobs."local.test/store:red" = image "peer";
          };
        };
        specialisation.next.configuration.system.nixos.tags = ["next"];
        specialisation.rotated.configuration.system.nixos.tags = ["rotated"];
        specialisation.collision.configuration = {
          system.nixos.tags = ["rotated"];
          system.services.worker.idr.containerd.nixSnapshotter.images.jobs."local.test/store:conflict" = image "blue";
        };
        specialisation.offline.configuration.system.nixos.tags = ["offline"];
      };
      testScript = ''
        import json
        import shlex

        cri = "crictl --config=/dev/null --timeout=15s --runtime-endpoint=unix://${rt.paths.socket} --image-endpoint=${rt.imageServiceEndpoint}"
        native = "ctr -a ${peer.paths.socket} -n jobs"
        box = "${box}"
        data = "${payload "red"}/share/color"
        tag = "${tag}"


        def run(cmd):
            return machine.succeed(cmd).strip()


        def put(path, obj):
            run(f"printf %s {shlex.quote(json.dumps(obj))} > {path}")


        def start(name, ref, nonroot=False, sandbox=None, options=None):
            spec = dict(metadata=dict(name=name, attempt=0), image=dict(image=ref), log_path=name + ".log")
            if nonroot:
                spec["linux"] = dict(security_context=dict(run_as_user=dict(value=1000), capabilities=dict(drop_capabilities=["ALL"])))
            if options:
                spec["linux"] = dict(security_context=dict(namespace_options=options))
            put("/run/app.json", spec)
            sid, path = sandbox or (pod, "/run/pod.json")
            cid = run(f"{cri} create --no-pull {sid} /run/app.json {path}")
            run(f"{cri} start {cid}")
            if nonroot:
                pid = json.loads(run(f"{cri} inspect {cid}"))["info"]["pid"]
                assert run(f"awk '/^Uid:/ {{print $3}}' /proc/{pid}/status") == "1000"
                assert int(run(f"awk '/^CapEff:/ {{print $2}}' /proc/{pid}/status"), 16) == 0
            return cid


        def read(cid):
            return run(f"{cri} exec {cid} {box} cat /share/color")


        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.fail("systemctl is-active worker.service")
        # Linux cannot ID-map the VM's overlay. Give just this image's
        # packages a disk-backed mount with the ownership of a real store.
        paths = "${red.idrImageClosure}/store-paths"
        run(f"mkdir /var/lib/packages && xargs -a {paths} cp -a --no-preserve=ownership -t /var/lib/packages")
        for path in run(f"cat {paths}").splitlines():
            run(f"mount --bind -o ro /var/lib/packages/{path.split('/')[-1]} {path}")
        with subtest("Failed GC root registration leaves the image available for a clean retry"):
            snapshots = "${rt.paths.root}/io.containerd.snapshotter.v1.nix"
            roots = f"{snapshots}/gcroots"
            run(f"mkdir -p {roots} && mount -t tmpfs -o ro,nodev,nosuid tmpfs {roots}")
            run("systemctl start worker.service")
            machine.wait_until_succeeds("systemctl is-failed ${rt.imagesReadyUnit}", timeout=60)
            assert not run("ctr -a ${rt.paths.socket} -n k8s.io images ls -q name==local.test/store:red")
            remaining = run(f"ls {snapshots}/snapshots")
            machine.fail("systemctl restart ${rt.imagesReadyUnit}")
            assert run(f"ls {snapshots}/snapshots") == remaining
            run(f"umount {roots} && systemctl restart worker-nix-snapshotter")
            run("systemctl restart ${rt.imagesReadyUnit}")
        machine.wait_for_unit("${rt.imagesReadyUnit}")
        machine.wait_for_unit("${peer.imagesReadyUnit}")
        assert "${rt.nixSnapshotter.socket}" != "${peer.nixSnapshotter.socket}"
        assert run(f"{native} run --rm --snapshotter nix local.test/store:red job {box} cat /share/color") == "peer"
        put("/run/pod.json", dict(metadata=dict(name="job", namespace="default", uid="job", attempt=0),
                                   log_directory="/var/log", linux=dict(cgroup_parent="system.slice",
                                   security_context=dict(namespace_options=dict(network=2)))))
        pod = run(f"{cri} runp --runtime shared /run/pod.json")
        red = start("red", "local.test/store:red")
        ordinary = start("portable", tag, nonroot=True)
        assert read(red) == "red"
        pid = json.loads(run(f"{cri} inspect {red}"))["info"]["pid"]
        assert run(f"stat -Lc %d:%i {data}") == run(f"stat -Lc %d:%i /proc/{pid}/root{data}")
        machine.fail(f"{cri} exec {red} {box} touch {data}")
        with subtest("A host runtime maps both the image and the read-only store into a Pod's user namespace"):
            ids = [dict(container_id=0, host_id=524288, length=65536)]
            options = dict(network=2, userns_options=dict(mode=0, uids=ids, gids=ids))
            put("/run/mapped.json", dict(metadata=dict(name="mapped", namespace="default", uid="mapped", attempt=0),
                                        log_directory="/var/log", linux=dict(cgroup_parent="system.slice",
                                        security_context=dict(namespace_options=options))))
            sid = run(f"{cri} runp --runtime shared /run/mapped.json")
            sandbox = (sid, "/run/mapped.json")
            mapped = start("mapped", "local.test/store:red", sandbox=sandbox, options=options)
            assert read(mapped) == "red"
            assert run(f"{cri} exec {mapped} {box} cat /proc/self/uid_map").split() == ["0", "524288", "65536"]
            assert run(f"{cri} exec {mapped} {box} stat -c %u:%g /nix/store {data}").split() == ["0:0", "0:0"]
            run(f"{cri} exec {mapped} {box} touch /written")
            machine.fail(f"{cri} exec {mapped} {box} touch {data}")
            portable = start("mapped-portable", tag, sandbox=sandbox, options=options)
            assert run(f"{cri} exec {portable} {box} stat -c %u:%g {box}") == "0:0"
            run(f"{cri} stopp {sid}")
            run(f"{cri} rmp {sid}")
        old = run("systemctl show -p InvocationID --value worker-nix-snapshotter")
        daemon = run("systemctl show -p MainPID --value worker")
        run("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test")
        assert old != run("systemctl show -p InvocationID --value worker-nix-snapshotter")
        run("systemctl is-active worker.service")
        assert daemon == run("systemctl show -p MainPID --value worker")
        run("systemctl is-active ${rt.imagesReadyUnit}")
        assert read(red) == "red"
        # Publish after offline startup, then discard the publisher's copies
        # from the VM's private writable store before asking CRI to pull.
        remote = "${remote}"
        unsigned = "${unsigned}"
        assert set(run("findmnt -n -o FSTYPE /nix/store").splitlines()) == {"overlay"}
        run("echo '${key}' > /run/test-key")
        run(f"nix store sign -k /run/test-key -r {remote}")
        run(f"nix copy --to file:///run/cache {remote} {unsigned}")
        closure = "${remote.idrImageClosure}"
        # Even a targeted delete scans .links. Give the VM its own so
        # the host's link count cannot exhaust virtiofsd's descriptors.
        run("mkdir -p /nix/store/.links && mount -t tmpfs -o nodev,nosuid,noexec tmpfs /nix/store/.links")
        run(f"nix-store --delete {remote} {unsigned} {closure} ${payload "remote"}")
        run(f"test ! -e {remote} && test ! -e ${payload "remote"}")
        run("echo '/:reader:current' > /run/cache-auth")
        run("systemd-run --unit=test-cache ${box} httpd -f -p 127.0.0.1:5001 -h /run/cache -c /run/cache-auth")
        machine.wait_for_open_port(5001)
        remote_ref = "${remote.image}:latest"
        proxy = run("systemctl show -p InvocationID --value worker-nix-snapshotter")
        run("umask 077 && mkdir -p /run/test-reader && echo 'machine 127.0.0.1 login reader password expired' > /run/test-reader/netrc")
        machine.fail(f"{cri} pull {remote_ref}")
        run(f"test ! -e {remote}")
        run("umask 077 && cd /run/test-reader && echo 'machine 127.0.0.1 login reader password current' > new && mv new netrc")
        machine.fail(f"{cri} pull nix:0{unsigned}:latest")
        assert "lacks a signature by a trusted key" in run("journalctl -u worker-nix-snapshotter --no-pager")
        run(f"test ! -e {unsigned}")
        run(f"{cri} pull {remote_ref}")
        assert proxy == run("systemctl show -p InvocationID --value worker-nix-snapshotter")
        run("systemctl stop test-cache")
        cached = start("remote", remote_ref, nonroot=True)
        assert read(cached) == "remote"
        run(f"skopeo --insecure-policy copy --dest-tls-verify=false --digestfile /run/digest docker-archive:/etc/oci.tar.gz docker://{tag}")
        registry_ref = tag.rsplit(":", 1)[0] + "@" + run("cat /run/digest")
        run(f"{cri} pull {registry_ref}")
        # The same registry under an undeclared name stays refused.
        machine.fail(f"{cri} pull {registry_ref.replace('127.0.0.1', 'localhost')}")
        pulled = start("registry", registry_ref)
        assert run(f"{cri} exec {pulled} {box} printenv VIA") == "registry"
        with subtest("An import restores a declared tag after a registry pull replaced it"):
            declared = json.loads(run(f"{cri} inspecti -o json {tag}"))["status"]["id"]
            replacement = json.loads(run(f"{cri} inspecti -o json {registry_ref}"))["status"]["id"]
            assert replacement != declared
            run(f"{cri} pull {tag}")
            machine.wait_until_succeeds(f"{cri} inspecti -o json {tag} | grep -F {replacement}")
            assert json.loads(run(f"{cri} inspecti -o json {tag}"))["status"]["id"] == replacement
            run("systemctl restart ${rt.imagesReadyUnit}")
            restored = json.loads(run(f"{cri} inspecti -o json {tag}"))["status"]
            assert restored["id"] == declared and restored["pinned"]
            assert run(f"{cri} exec {pulled} {box} printenv VIA") == "registry"
        images = "ctr -a ${rt.paths.socket} -n k8s.io images"
        jobs = "ctr -a ${rt.paths.socket} -n jobs images"
        run("zcat /etc/oci.tar.gz > /run/oci.tar")
        run(f"{jobs} import --local --no-unpack /run/oci.tar")
        run(f"{jobs} tag --local $({jobs} ls -q) local.test/store:conflict")
        machine.fail("/run/booted-system/specialisation/collision/bin/switch-to-configuration test")
        run("systemctl is-failed ${rt.imagesReadyUnit}")
        assert not run(f"{images} ls -q name==local.test/store:blue")
        run("/run/booted-system/specialisation/next/bin/switch-to-configuration test")
        assert run(f"{jobs} ls -q name==local.test/store:conflict") == "local.test/store:conflict"
        run("systemctl is-active ${rt.imagesReadyUnit}")
        assert daemon == run("systemctl show -p MainPID --value worker")
        assert read(red) == "red"
        assert read(start("blue", "local.test/store:blue")) == "blue"
        assert "${rt.paths.root}/io.containerd.snapshotter.v1.nix/gcroots/" in run(f"nix-store -q --roots {data}")
        # Target the archive and payload to avoid sweeping the entire VM store.
        run(f"nix-store --delete {remote}")
        assert "/gcroots/" in run(f"nix-store -q --roots {closure}")
        machine.fail(f"nix-store --delete {closure}")
        assert read(cached) == "remote"
        run("systemctl restart worker-nix-snapshotter.service")
        machine.wait_for_unit("${rt.imagesReadyUnit}")
        assert read(red) == "red"
        assert json.loads(run(f"{cri} inspect {red}"))["info"]["pid"] == pid
        run("/run/booted-system/bin/switch-to-configuration test")
        assert read(start("rollback", "local.test/store:red")) == "red"
        run(f"{cri} exec {ordinary} {box} true")
        run(f"{cri} stopp {pod}")
        run(f"{cri} rmp {pod}")
        run(f"{cri} rmi {remote_ref}")
        machine.wait_until_succeeds(f"nix-store --delete {closure} ${payload "remote"}", timeout=30)
        run("/run/booted-system/specialisation/offline/bin/switch-to-configuration test")
        run("systemctl is-active ${rt.imagesReadyUnit}")
        local = "crictl --config=/dev/null --runtime-endpoint=unix://${rt.paths.socket}"
        run("systemd-run --unit=reachable-cache ${box} httpd -f -p 127.0.0.1:5002 -h /run/cache")
        machine.wait_for_open_port(5002)
        machine.fail(f"{local} pull {remote_ref}")
        run(f"test ! -e {remote}")
        machine.fail(f"{local} pull {registry_ref}")
        assert json.loads(run(f"{local} inspecti -o json local.test/store:red"))["status"]["pinned"]
        run("systemctl stop worker.service")
        run("/run/booted-system/bin/switch-to-configuration test")
        machine.fail("systemctl is-active worker.service")
      '';
    });
  };
}
