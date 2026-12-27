# Exercise the framework with a daemon that deliberately leaves its
# workers running. A ready sandbox holds a shim even with no containers.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.surviving-processes = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "surviving-processes";

      nodes.beta = {config, ...}: let
        image = pkgs.dockerTools.buildImage {
          name = "local.test/probe";
          tag = "v1";
          config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
        };
        active = name: lib.elem name config.system.nixos.tags;
        runtime = name: net: let
          base = "/run/${name}";
          socket =
            if name == "meshrt" && active "socket"
            then "${base}/new.sock"
            else "${base}/containerd.sock";
          file = (pkgs.formats.toml {}).generate "${name}.toml" {
            version = 3;
            root = "/var/lib/${name}";
            state = "${base}/state";
            grpc.address = socket;
            ttrpc.address = "${base}/containerd.ttrpc";
            plugins."io.containerd.nri.v1.nri".socket_path = "${base}/nri.sock";
            plugins."io.containerd.cri.v1.images".pinned_images.sandbox = "local.test/probe:v1";
            plugins."io.containerd.cri.v1.runtime".cni.bin_dirs = ["${pkgs.cni-plugins}/bin"];
            plugins."io.containerd.cri.v1.runtime".cni.conf_dir = "/etc/cni/${name}";
            plugins."io.containerd.cri.v1.runtime".netns_mounts_under_state_dir = true;
            plugins."io.containerd.cri.v1.runtime".containerd.runtimes.runc.options.SystemdCgroup = true;
          };
        in {
          idr.network = net // {confine = false;};
          idr.slice.enable = name == "rootrt" && active "sliced";
          # Only the mesh instance supplies an application check. The
          # other two rely on automatic detection of surviving workers.
          idr.drain = lib.mkIf (name == "meshrt") {
            triggers = [socket];
            check = [
              (pkgs.writers.writeNu "check-sandboxes" ''
                def main [socket: string] {
                  if ("/run/accepting" | path exists) { error make {msg: "Close admission"} }
                  let pods = (^${pkgs.cri-tools}/bin/crictl --config=/dev/null $"--runtime-endpoint=unix://($socket)" pods -q | complete)
                  if $pods.exit_code != 0 { error make {msg: $pods.stderr} }
                  if ($pods.stdout | str trim) != "" { error make {msg: "Drain CRI sandboxes"} }
                }
              '')
              socket
            ];
          };
          idr.sharedMounts."${name}-data" = {
            source =
              if active "missing" && name == "meshrt"
              then "/srv/missing"
              else if active "blue" || active "restart"
              then "/srv/blue"
              else if name == "hostrt"
              then "/srv/backed"
              else "/srv/red";
            target = "/run/${name}-view";
            onChange =
              if active "restart"
              then "restart"
              else "none";
            propagation =
              if name == "rootrt"
              then "receive"
              else "bidirectional";
          };
          process.argv = ["${pkgs.containerd}/bin/containerd" "--config" (toString file)];
          systemd.service = {
            path = [pkgs.containerd pkgs.runc pkgs.iptables];
            serviceConfig = {
              User = "root";
              Type = "notify";
              Delegate = true;
              PrivateNetwork = lib.mkIf (name == "rootrt" && active "private") true;
              KillMode = "process";
              TasksMax = "infinity";
              RuntimeDirectory = name;
              RuntimeDirectoryPreserve = "yes";
              StateDirectory = name;
            };
          };
        };
      in {
        virtualisation.memorySize = lib.mkForce 2304;
        boot.kernelModules = ["overlay" "br_netfilter"];
        environment.etc."probe-image.tar.gz".source = image;
        environment.etc."cni/meshrt/01-bridge.conflist".text = builtins.toJSON {
          cniVersion = "1.0.0";
          name = "probe";
          plugins = [
            {
              type = "bridge";
              bridge = "verify0";
              ipam = {
                type = "host-local";
                subnet = "10.61.1.0/24";
              };
            }
          ];
        };
        environment.systemPackages = [pkgs.cri-tools pkgs.containerd pkgs.runc];
        environment.etc."probe-busybox".source = "${pkgs.busybox}/bin/busybox";
        systemd.tmpfiles.rules =
          lib.concatMap (name: [
            "d /srv/${name} 0755 root root -"
            "f /srv/${name}/value 0644 root root - ${name}"
            "d /srv/${name}/child 0755 root root -"
          ]) ["red" "blue"]
          ++ ["f /srv/backed/value 0644 root root - red"];
        systemd.mounts = [
          {
            where = "/srv/backed";
            what =
              if active "backing"
              then "replacement"
              else "original";
            type = "tmpfs";
            wantedBy = ["local-fs.target"];
          }
        ];
        idr.network.physical.enable = true;
        networking.firewall.filterForward = true;
        systemd.network.networks."05-test-eth1" = {
          matchConfig.Name = "eth1";
          address = ["192.168.1.2/24"];
        };
        system.services = {
          hostrt = runtime "hostrt" {placement = "physical";};
          rootrt = runtime "rootrt" (lib.optionalAttrs (!(active "private")) {placement = "root";});
          meshrt = lib.mkIf (!(active "remove" || active "retire")) (runtime "meshrt" (
            if active "move"
            then {placement = "physical";}
            else {join = "app";}
          ));
          app.systemd.service.enable = lib.mkIf (active "retire") false;
        };
        specialisation =
          lib.genAttrs ["blue" "restart" "move" "remove" "retire" "backing" "private" "sliced" "socket" "missing"] (name: {
            configuration.system.nixos.tags = [name];
          })
          // {
            provider.configuration = {
              systemd.services.prepare-volume.serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${pkgs.coreutils}/bin/test -d /srv/red";
              };
              system.services.rootrt.idr.sharedMounts.rootrt-data.requires = ["prepare-volume.service"];
            };
          };
      };
      testScript =
        meshFixture.script
        + ''
          import shlex
          from datetime import timedelta

          setup_mesh()
          units = ["meshrt", "rootrt", "hostrt"]


          def get(cmd):
              return beta.succeed(cmd).strip()


          def cri(unit, cmd):
              return f"crictl --config=/dev/null --runtime-endpoint=unix:///run/{unit}/containerd.sock --timeout 15s {cmd}"


          def pid(unit):
              return get(f"systemctl show -p MainPID --value {unit}.service")


          def net(process):
              return get(f"stat -Lc %i /proc/{process}/ns/net")


          def source(process, path):
              return get(f"cat /proc/{process}/root/{path}/value")


          def put(path, obj):
              get(f"printf %s {shlex.quote(json.dumps(obj))} > {path}")


          def sandbox(unit, name, host=True):
              spec = f"/run/{name}.json"
              get(f"mkdir -p /var/log/{name}")
              put(spec, dict(metadata=dict(name=name, namespace="default", uid=name + "-uid", attempt=0),
                             log_directory=f"/var/log/{name}",
                             linux=dict(cgroup_parent="system.slice",
                                        security_context=dict(namespace_options=dict(network=2 if host else 0)))))
              return (unit, get(cri(unit, "runp " + spec)), spec)


          def create(pod, name, propagation=1):
              unit, sid, spec = pod
              path = f"/run/{name}-container.json"
              put(path, dict(metadata=dict(name=name, attempt=0), image=dict(image="local.test/probe:v1"),
                             command=[box, "sleep", "86400"], log_path=name + ".log",
                             mounts=[dict(container_path="/data", host_path=f"/run/{unit}-view",
                                          readonly=False, propagation=propagation)]))
              cmd = cri(unit, f"create --no-pull {sid} {path} {spec}")
              cid = get(cmd)
              get(cri(unit, "start " + cid))
              app = str(json.loads(get(cri(unit, "inspect " + cid)))["info"]["pid"])
              shim = get(f"awk '/^PPid:/{{print $2}}' /proc/{app}/status")
              assert "containerd-shim" in get(f"cat /proc/{shim}/comm")
              return unit, cid, app, shim


          def verify(task, expected):
              unit, cid, app, shim = task
              info = json.loads(get(cri(unit, "inspect " + cid)))
              assert info["status"]["state"] == "CONTAINER_RUNNING"
              assert str(info["info"]["pid"]) == app
              assert get(f"awk '/^PPid:/{{print $2}}' /proc/{app}/status") == shim
              assert source(app, "data") == expected
              return get(f"nsenter -t {pid(unit)} -n -- " + cri(unit, f"exec {cid} {box} cat /data/value")) == expected


          def drain(unit):
              for cid in get(cri(unit, "ps -q")).splitlines():
                  get(cri(unit, "stop --timeout 1 " + cid))
              for sid in get(cri(unit, "pods -q")).splitlines():
                  get(cri(unit, "stopp " + sid))
                  get(cri(unit, "rmp " + sid))
              assert not get(cri(unit, "pods -q"))
              assert get(f"cat /sys/fs/cgroup/system.slice/{unit}.service/cgroup.procs") == pid(unit)


          def switch(name="", blocked=None):
              system = "/run/booted-system" + (f"/specialisation/{name}" if name else "")
              status, out = beta.execute(f"{system}/bin/switch-to-configuration test > /run/last-switch 2>&1",
                                         timeout=timedelta(seconds=100))
              if blocked:
                  log = get("cat /run/last-switch")
                  assert status and blocked in log and "idr-service-drain" in log, log
                  assert "stopping the following units" not in log, log
              else:
                  assert status == 0, get("tail -40 /run/last-switch")


          box = get("readlink -f /etc/probe-busybox")
          get("gzip -dc /etc/probe-image.tar.gz > /run/image.tar")
          for unit in units:
              beta.wait_for_unit(unit + ".service")
              get(f"test -S /run/{unit}/nri.sock")
              get(f"ctr -a /run/{unit}/containerd.sock -n k8s.io images import --local /run/image.tar")
          assert len({net(pid(u)) for u in units}) == 3

          with subtest("ordinary restarts preserve CRI tasks and propagation"):
              pods = [sandbox(u, u) for u in units]
              tasks = [create(p, p[0]) for p in pods]
              original = [pid(u) for u in units]
              get("systemctl restart meshrt rootrt hostrt")
              for task, before in zip(tasks, original):
                  assert pid(task[0]) != before and verify(task, "red")
              get(f"nsenter -t {pid('meshrt')} -m -- mount -t tmpfs tmpfs /run/meshrt-view/child")
              get(f"touch /proc/{pid('meshrt')}/root/run/meshrt-view/child/marker")
              get(f"test -f /proc/{tasks[0][2]}/root/data/child/marker")
              beta.fail("test -f /srv/red/child/marker")
              get(f"nsenter -t {pid('meshrt')} -m -- umount /run/meshrt-view/child")
              beta.fail(f"test -f /proc/{tasks[0][2]}/root/data/child/marker")
              isolated = sandbox("meshrt", "isolated", False)
              separate = create(isolated, "isolated")
              assert net(separate[2]) != net(pid("meshrt"))

          with subtest("reject disruptive switches before any unit stops"):
              stable = [pid(u) for u in units]
              switch()
              for change in ["blue", "restart", "move", "remove", "retire", "socket"]:
                  switch(change, "Drain CRI sandboxes")
                  assert stable == [pid(u) for u in units]
                  assert all(verify(task, "red") for task in tasks + [separate])
              get("mv /srv/red /srv/previous")
              get("mkdir /srv/red")
              switch(blocked="Drain CRI sandboxes")
              get("rmdir /srv/red")
              get("mv /srv/previous /srv/red")
              assert verify(create(pods[0], "another"), "red")

          with subtest("an interrupted provider-only switch still requires a drain"):
              # Both inventory paths already point at the new generation,
              # but the running service still has its original receipt.
              new = "/run/booted-system/specialisation/provider/etc"
              inventory = f"{new}/idr-service-drain.json"
              status, diagnostic = beta.execute(
                  f"${lib.getExe (pkgs.pkgsLinux.callPackage ../mounts {})} drain {inventory} {inventory} {new}/idr-shared-mounts.json 2>&1"
              )
              assert status and "rootrt.service: user error (Drain surviving processes" in diagnostic, diagnostic
              assert verify(tasks[1], "red")

          with subtest("the delegated cgroup protects workers independently of CRI"):
              drain("meshrt")
              switch("backing", "hostrt.service: user error (Drain surviving processes")
              switch("private", "rootrt.service: user error (Drain surviving processes")
              switch("sliced", "rootrt.service: user error (Drain surviving processes")
              switch("blue", "Drain surviving processes")
              for unit in ["rootrt", "hostrt"]:
                  drain(unit)
              get("touch /run/accepting")
              switch("remove", "Close admission")
              get("rm /run/accepting")

          with subtest("a retry checks the installed tree after an incomplete activation"):
              beta.fail("/run/booted-system/specialisation/missing/bin/switch-to-configuration test")
              get("grep -q /srv/missing /run/current-system/etc/idr-shared-mounts.json")
              task = create(sandbox("meshrt", "retry"), "retry")
              assert verify(task, "red")
              get("mkdir /srv/missing")
              switch("missing", "Drain CRI sandboxes")
              assert verify(task, "red")
              drain("meshrt")

          with subtest("an idle runtime can switch live and start new containers with propagation"):
              before = pid("meshrt")
              threads = "/sys/fs/cgroup/system.slice/rootrt.service/threads"
              get(f"mkdir {threads}")
              get(f"echo threaded > {threads}/cgroup.type")
              switch("blue")
              get(f"rmdir {threads}")
              assert before == pid("meshrt")
              pod = sandbox("meshrt", "blue")
              task = create(pod, "blue")
              assert verify(task, "blue")
              assert verify(create(pod, "peer", propagation=2), "blue")
              assert verify(create(sandbox("rootrt", "receive"), "receive"), "blue")
              get(f"nsenter -t {pid('meshrt')} -n -- " + cri("meshrt", f"exec {task[1]} {box} touch /data/written"))
              get("test -f /srv/blue/written")
              beta.fail("test -f /srv/red/written")
              drain("meshrt")
              drain("rootrt")

          with subtest("a sandbox alone protects the runtime even while the daemon is stopped"):
              pod = sandbox("meshrt", "empty")
              assert not get(cri("meshrt", "ps -q"))
              switch("remove", "Drain CRI sandboxes")
              get("systemctl stop meshrt")
              assert pid("meshrt") == "0"
              switch("retire", "Drain surviving processes")
              get("systemctl start meshrt")
              assert json.loads(get(cri("meshrt", "inspectp " + pod[1])))["status"]["state"] == "SANDBOX_READY"
              drain("meshrt")

          with subtest("drained moves and retirement release resources"):
              switch("move")
              task = create(sandbox("meshrt", "moved"), "moved")
              assert net(task[2]) == net(pid("hostrt"))
              assert verify(task, "red")
              drain("meshrt")
              switch("restart")
              task = create(sandbox("meshrt", "returned"), "returned")
              assert net(task[2]) == net(pid("app"))
              assert verify(task, "blue")
              drain("meshrt")
              switch("retire")
              beta.fail("test -e /run/netns/idr-mesh-app")
              assert not get("systemctl --failed --no-legend")
        '';
    });
  };
}
