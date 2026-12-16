top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.containerd-images = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (config.node) pkgs;
      box = "${pkgs.busybox}/bin/busybox";
      archive = color:
        pkgs.dockerTools.buildImage {
          name = "fixture.invalid/source";
          copyToRoot = pkgs.writeTextDir "color" color;
          config = {
            Entrypoint = [box "sleep" "600"];
            Env = ["COLOR=${color}"];
          };
        };
      red = archive "red";
      guest = top.self.containerdImages.withRepoDigest red;
      alternate = pkgs.dockerTools.buildImage {
        name = "local.test/sandbox";
        config.Entrypoint = ["${pkgs.kubernetes.pause}/bin/pause" "alternate"];
      };
      sandbox = "${alternate.imageName}:${alternate.imageTag}";
      # Give the plain Docker layer the OCI tar media type. Record the
      # original manifest digest independently of the importer's conversion.
      plainOCI = pkgs.writers.writeNu "plain-oci" ''
        ^${lib.getExe pkgs.skopeo} --insecure-policy --tmpdir $env.TMPDIR copy --dest-oci-accept-uncompressed-layers docker-archive:${archive "blue"} oci:layout:wrong
        cd layout
        let index = open index.json
        let src = "blobs/sha256" | path join ($index.manifests.0.digest | str substring 7..)
        let manifest = open -r $src | from json | update layers.0.mediaType "application/vnd.oci.image.layer.v1.tar" | to json -r
        let hash = $manifest | hash sha256
        let digest = $"sha256:($hash)"
        $manifest | save -f ("blobs/sha256" | path join $hash)
        $index | update manifests.0.digest $digest | update manifests.0.size ($manifest | str length) | to json -r | save -f index.json
        $digest | save $env.digest
        ^tar --sort=name --owner=0 --group=0 --mtime=@1 -cf $env.out oci-layout index.json blobs
      '';
      blue = pkgs.runCommand "blue.oci.tar" {outputs = ["out" "digest"];} ''${plainOCI}'';
      interrupted = (import ../prepare.nix {inherit pkgs;}) "local.test/lost:red" red;
      runtime = with top.self.modules.service; [containerd containerd-images];
      rt = config.nodes.machine.system.services.worker.services.rt;
      c = rt.idr.containerd;
    in {
      name = "containerd-images";
      nodes.machine = {config, ...}: let
        active = tag: lib.elem tag config.system.nixos.tags;
        ready = config.system.services.worker.services.rt.idr.containerd.imagesReadyUnit;
      in {
        imports = with top.self.modules.nixos; [sops secrets systemd mesh containerd containerd-images];
        virtualisation.memorySize = 1536;
        environment.systemPackages = [pkgs.containerd pkgs.cri-tools];
        environment.etc."interrupted".source = interrupted;
        system.services = {
          native = {
            imports = [top.self.modules.service.containerd];
          };
          worker = {
            process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
            systemd.service = {
              wants = [ready];
              after = [ready];
              serviceConfig.ExecStartPre = "${pkgs.systemd}/bin/systemctl is-active --quiet ${ready}";
            };
            services.rt = {
              imports = runtime;
              idr.containerd = {
                cri.enable = true;
                settings.plugins."io.containerd.server.v1.grpc".address = "/run/worker-rt/custom.sock";
                settings.plugins."io.containerd.cri.v1.images".pinned_images.sandbox = lib.mkIf (active "alternate") sandbox;
                images."k8s.io" = lib.mkMerge [
                  (lib.mkIf (!(active "blue" || active "alternate")) {
                    "local.test/app:red" = lib.mkIf (!active "both") guest;
                    "local.test/app:shared" = guest;
                  })
                  (lib.mkIf (active "both" || active "blue") {"local.test/app:blue" = blue;})
                  (lib.mkIf (active "alternate") {${sandbox} = alternate;})
                ];
              };
            };
          };
        };
        specialisation = lib.genAttrs ["both" "blue" "alternate" "first" "broken" "retired"] (tag: {
          configuration.system.nixos.tags = [tag];
          configuration.system.services.native = lib.mkIf (lib.elem tag ["first" "broken" "alternate" "retired"]) {
            imports = [top.self.modules.service.containerd-images];
            systemd.service.enable = tag != "alternate";
            idr.containerd.images.jobs."local.test/jobs:red" = lib.mkIf (tag != "retired") red;
            idr.containerd.images.lost."local.test/lost:red" = lib.mkIf (tag == "broken") red;
            idr.containerd.imageSnapshotters.lost = lib.mkIf (tag == "broken") "missing-driver";
          };
        });
      };
      testScript = ''
        import json
        import shlex
        from pathlib import Path

        rt = "${rt.systemd.unitName}.service"
        helper = "${c.imagesReadyUnit}"
        socket = "${c.paths.socket}"
        pause = "${c.settings.plugins."io.containerd.cri.v1.images".pinned_images.sandbox}"
        cri = f"crictl --config=/dev/null --timeout=15s --runtime-endpoint=unix://{socket}"
        images = f"ctr -a {socket} -n k8s.io images"
        red = "local.test/app:red"
        shared = "local.test/app:shared"
        blue = "local.test/app:blue"
        box = "${box}"


        def run(cmd):
            return machine.succeed(cmd).strip()


        def status(ref):
            return json.loads(run(f"{cri} inspecti -o json {ref}"))["status"]


        def pinned(ref):
            return run(f"""{images} ls -q 'name=={ref},labels."io.cri-containerd.pinned"==pinned'""") == ref


        def pid(unit):
            return run(f"systemctl show -p MainPID --value {unit}")


        def switch(tag=""):
            system = "/run/booted-system" + (f"/specialisation/{tag}" if tag else "")
            run(f"{system}/bin/switch-to-configuration test")


        def write(path, obj):
            run(f"printf %s {shlex.quote(json.dumps(obj))} > {path}")


        def start(color, ref, volume=None):
            mounts = [dict(container_path="/disk", readonly=True, image=dict(image=volume))] if volume else []
            write("/run/app.json", dict(metadata=dict(name=color, attempt=0), image=dict(image=ref),
                                        mounts=mounts, log_path=color + ".log"))
            cid = run(f"{cri} create --no-pull {pod} /run/app.json /run/pod.json")
            run(f"{cri} start {cid}")
            assert run(f"{cri} exec {cid} {box} printenv COLOR") == color
            return cid


        machine.start()
        machine.wait_for_unit("native.service")
        machine.wait_for_unit("worker.service")
        with subtest("A live switch adds the importer to an active daemon and waits for it"):
            native = "ctr -a /run/native/containerd.sock -n jobs"
            old = pid("native")
            assert not run(f"{native} images ls -q")
            switch("first")
            assert old == pid("native")
            run("systemctl is-active native-images.service")
            assert run(f"{native} images ls -q") == "local.test/jobs:red"
            event = json.loads(run("journalctl -b -u native-images -o cat | grep -F 'idr-containerd-images' | tail -n 1"))
            assert event["images"] == 1 and not event["failed"]
            assert event["seconds"] > 0 and event["cpu_seconds"] > 0
            assert run(f"{native} run --rm local.test/jobs:red job {box} printenv COLOR") == "red"

        with subtest("Failed unpack and interrupted staging in a retired namespace"):
            lost = "ctr -a /run/native/containerd.sock -n lost images"
            machine.fail("/run/booted-system/specialisation/broken/bin/switch-to-configuration test")
            run("systemctl is-failed native-images.service")
            assert not run(f"{lost} ls -q")
            info = json.loads(run("cat /etc/interrupted/image.json"))
            run(f"{lost} import --local --no-unpack --label io.idr.image.v1={info['key']} /etc/interrupted/image.tar")
            foreign = f"idr.invalid/import/{'0' * 64}@{info['digest']}"
            run(f"{lost} tag --local {info['stage']} {foreign}")
            assert set(run(f"{lost} ls -q").splitlines()) == {info["stage"], foreign}
            switch("first")
            run("systemctl is-active native-images.service")
            assert run(f"{lost} ls -q") == foreign

        with subtest("Retiring a native image removes only what the import named"):
            run(f"{native} images tag --local local.test/jobs:red local.test/jobs:copy")
            run(f"{native} run -d local.test/jobs:red running")
            switch("retired")
            run("systemctl is-active native-images.service")
            assert run(f"{native} images ls -q") == "local.test/jobs:copy"
            assert run(f"{lost} ls -q") == foreign
            run(f"{native} images tag --local local.test/jobs:copy local.test/jobs:red")
            run(f"{native} images label local.test/jobs:red io.idr.image.v1=foreign")
            machine.fail("/run/booted-system/specialisation/first/bin/switch-to-configuration test")
            run("systemctl is-failed native-images.service")
            assert run(f"""{native} images ls -q 'labels."io.idr.image.v1"==foreign'""") == "local.test/jobs:red"
            assert run(f"{native} tasks exec --exec-id check running {box} printenv COLOR") == "red"
            run(f"{native} tasks rm -f running")
            run(f"{native} containers rm running")
            switch()

        with subtest("A restart restores references and an ID that a pull replaced"):
            assert status(pause)["pinned"] and status(red)["pinned"]
            config_id = status(red)["id"]
            assert status(shared)["id"] == config_id
            canonical = "local.test/app@" + info["digest"]
            assert status(red)["repoDigests"] == [canonical]
            assert set(run(f"{images} ls -q").splitlines()) == {pause, red, shared, config_id, canonical}
            assert pinned(canonical) and not pinned(config_id)
            run(f"{images} rm {config_id}")
            run(f"{images} tag --local {pause} {config_id}")
            for ref in (shared, canonical):
                run(f"{images} label {ref} io.idr.image.v1= io.idr.pin.v1= io.cri-containerd.pinned=")
                assert not pinned(ref)
            run(f"systemctl restart {helper}")
            alias = f"name=={config_id},target.digest=={info['digest']}"
            assert run(f"{images} ls -q {alias}") == config_id and not pinned(config_id)
            assert pinned(red) and pinned(shared) and pinned(canonical)
            assert status(shared)["repoDigests"] == [canonical]
            run(f"{images} rm {config_id} {canonical}")
            run(f"systemctl restart {helper}")
            assert run(f"{images} ls -q {alias}") == config_id and not pinned(config_id)
            assert status(shared)["repoDigests"] == [canonical] and pinned(canonical)

        with subtest("Repairing a migration digest respects a separate pin"):
            earlier = "local.test/app@sha256:" + "0" * 64
            run(f"{images} tag --local {red} {earlier}")
            machine.wait_until_succeeds(f"{cri} inspecti -o json {red} | grep -F {earlier}")
            assert status(red)["repoDigests"][0] == earlier and pinned(earlier)
            machine.fail(f"systemctl restart {helper}")
            assert pinned(earlier) and pinned(canonical)
            run(f"{images} label {earlier} io.cri-containerd.pinned=")
            run(f"systemctl restart {helper}")
            assert status(red)["repoDigests"] == [canonical] and pinned(canonical)

        with subtest("One restart recovers both CRI references to a missing shared config"):
            assert run(f"ctr -a {socket} -n k8s.io content rm {config_id}") == config_id
            for ref in (red, shared, canonical):
                machine.fail(f"{images} check -q name=={ref}")
            run(f"systemctl restart {rt}")
            machine.wait_for_unit(helper)
            for ref in (red, shared):
                info = status(ref)
                assert info["id"] == config_id and info["pinned"] and ref in info["repoTags"]
            write("/run/pod.json", dict(metadata=dict(name="job", namespace="default", uid="job", attempt=0),
                                         log_directory="/var/log", linux=dict(cgroup_parent="system.slice",
                                         security_context=dict(namespace_options=dict(network=2)))))
            pod = run(f"{cri} runp /run/pod.json")
            first = start("red", shared)
            assert json.loads(run(f"{cri} inspect {first}"))["status"]["imageRef"] == canonical
            before = (pid(rt), pid("worker"))

        with subtest("A declared image replaces another one under its name"):
            run(f"{images} tag --local {red} {blue}")
            switch("both")
            run(f"systemctl is-active {helper}")
            assert status(red)["id"] == config_id
            digest = Path("${blue.digest}").read_text().strip()
            assert run(f"{images} ls -q name=={blue},target.digest=={digest}") == blue
            assert status(blue)["pinned"]
            assert status(red)["id"] != status(blue)["id"]

        with subtest("The remaining sibling supplies a read-only CRI image volume by ID"):
            assert not pinned(red) and pinned(shared) and status(shared)["pinned"]
            assert pinned(canonical) and status(canonical)["id"] == config_id
            second = start("blue", blue, status(canonical)["id"])
            assert run(f"{cri} exec {second} {box} cat /disk/color") == "red"
            machine.fail(f"{cri} exec {second} {box} touch /disk/write")

        with subtest("Retirement and rollback leave running tasks and unrelated pins alone"):
            run(f"{images} tag --local {blue} local.test/other:keep")
            switch("blue")
            assert not pinned(canonical) and not status(red).get("pinned", False)
            assert status(blue)["pinned"]
            assert run(f"{cri} exec {second} {box} cat /disk/color") == "red"
            assert run(f"{cri} exec {first} {box} printenv COLOR") == "red"
            switch()
            assert status(red)["pinned"] and pinned(canonical)
            assert not pinned(blue)
            assert status("local.test/other:keep")["pinned"]
            run(f"{images} label {blue} io.cri-containerd.pinned=pinned")
            assert run(f"{cri} exec {second} {box} printenv COLOR") == "blue"
            assert before == (pid(rt), pid("worker"))

        with subtest("Daemon restart restores a missing sandbox image"):
            old = pid(rt)
            run(f"{images} rm {pause}")
            machine.wait_until_fails(f"{cri} inspecti {pause}")
            run(f"systemctl restart {rt}")
            machine.wait_for_unit(helper)
            assert old != pid(rt) and status(pause)["pinned"]
            assert pinned(blue)
            assert run(f"{cri} exec {first} {box} printenv COLOR") == "red"
            run(f"{cri} stopp {pod}")
            run(f"{cri} rmp {pod}")

        with subtest("Sandbox rollback never leaves pinned ID aliases"):
            other = "${sandbox}"
            for tag, retired, current in [("alternate", pause, other), ("", other, pause), ("alternate", pause, other)]:
                previous_id = status(retired)["id"]
                switch(tag)
                run(f"systemctl is-active {helper}")
                assert status(current)["pinned"]
                assert not run(f"{images} ls -q name=={retired}")
                assert not pinned(previous_id) and pinned(blue)
                if tag == "alternate":
                    assert run("systemctl show -p LoadState --value native-images.service") == "masked"
                    assert not status(red).get("pinned", False)
                    run(f"{cri} rmi {config_id}")
                    assert {red, shared, canonical, config_id}.isdisjoint(run(f"{images} ls -q").splitlines())
            fresh = run(f"{cri} runp /run/pod.json")
            run(f"{cri} stopp {fresh}")
            run(f"{cri} rmp {fresh}")
      '';
    });
  };
}
