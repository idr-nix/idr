# Many services of one machine that use the cluster, started together and
# again: each gets the monitors' addresses, and so its ceph.conf.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    self',
    ...
  }: let
    common = import ./common.nix {inherit top lib self';};
    names = map (index: "c${toString index}") (lib.range 1 8);
    meshIdOf = name: lib.concatStrings (lib.genList (_: "${lib.removePrefix "c" name}d") 6);
    declaration = common.cluster {
      idr.ceph.clients = lib.genAttrs names (name: {
        meshId = meshIdOf name;
        psk = common.key "client-psk";
        key = common.key "client-other";
        caps.mon = "allow r";
      });
    };
  in {
    checks.ceph-clients = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-clients";

      nodes = lib.mkMerge [
        (lib.mapAttrs (name: local: {
            imports = [(common.machine name)];
            system.services.ceph = common.service declaration local;
          })
          common.daemons)
        {
          gamma = {
            config,
            pkgs,
            ...
          }: {
            system.services = lib.genAttrs names (name: {
              imports = [top.self.modules.service.mesh config.system.services.ceph.idr.ceph.clients.${name}.module common.manual];
              idr.mesh.id = meshIdOf name;
              process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
              systemd.service.serviceConfig.DynamicUser = true;
            });
          };
        }
      ];

      testScript =
        common.script
        + ''
          names = [${lib.concatMapStringsSep ", " (name: "\"${name}\"") names}]

          def told(name):
              return gamma.execute(f"test -e /run/idr-ceph-{name}-{name}/ceph.conf")[0] == 0

          def all_told(round):
              try:
                  retry(lambda _: all(told(name) for name in names), timeout_seconds=60)
              except Exception:
                  missing = [name for name in names if not told(name)]
                  known = [name for name in names if told(name)][:1]
                  for name in missing[:2] + known:
                      print(f"round {round}, {name}, told: {told(name)}")
                      for question in [f"cat /run/idr-mesh-agent/peers/{name}.json", f"find /var/lib/idr-mesh/shared/{name} -ls", "ls -la /run/idr-mesh-agent/peers /run/idr-mesh-agent/registered"]:
                          print(gamma.execute(question)[1])
                  print(gamma.execute("journalctl --no-pager -u idr-mesh-agent -u idr-mesh-netd -u idr-etcd-proxy-main | tail -n 200")[1])
                  raise

          # With the cluster, while its monitors first tell their addresses.
          def peers_state(machine, services):
              for service in services:
                  for question in [f"head -c 1500 /run/idr-mesh-agent/peers/{service}.json", f"find /var/lib/idr-mesh/shared/{service} -ls"]:
                      print(f"{service}: {question}")
                      print(machine.execute(question)[1])
              for question in [
                  "ls -l /run/idr-mesh-agent/peers /run/idr-mesh-agent/registered /run/idr-mesh-netd",
                  "ps -o pid,ppid,stat,etime,wchan:24,args --ppid $(systemctl show -P MainPID idr-mesh-agent)",
                  "ps -Lo pid,tid,stat,etime,wchan:24,comm -p $(systemctl show -P MainPID idr-mesh-agent)",
                  "ss -tnp | grep -i mesh",
                  "touch /run/idr-mesh-netd/x.json; mv /run/idr-mesh-netd/x.json /run/idr-mesh-netd/y.json; rm /run/idr-mesh-netd/y.json; sleep 8; ls -l --time-style=full-iso /run/idr-mesh-agent/peers; date",
                  "journalctl --no-pager -u idr-mesh-agent -u idr-mesh-netd -u idr-etcd-proxy-main | tail -n 300",
              ]:
                  print(question)
                  print(machine.execute(question)[1])

          try:
              form_cluster(*[(gamma, name) for name in names])
          except Exception:
              for machine in [alpha, beta, gamma]:
                  print(f"mesh state of {machine.name}")
                  peers_state(machine, ["ceph"] + (names[:2] if machine is gamma else []))
              raise
          with subtest("every service has the monitors' addresses as the cluster forms"):
              all_told("first")
              gamma.succeed("systemctl stop " + " ".join(f"idr-mesh-netns@{name}.service" for name in names))
              gamma.wait_until_fails("ls /run/idr-ceph-c*-c*/ceph.conf", timeout=60)
          for round in range(3):
              with subtest(f"every service has the monitors' addresses, round {round}"):
                  gamma.succeed("systemctl start --no-block " + " ".join(f"{name}.service" for name in names))
                  all_told(round)
                  gamma.succeed("systemctl stop " + " ".join(f"idr-mesh-netns@{name}.service" for name in names))
                  gamma.wait_until_fails("ls /run/idr-ceph-c*-c*/ceph.conf", timeout=60)

          def snapshots():
              return all(gamma.execute(f"test -e /run/idr-mesh-agent/peers/{name}.json")[0] == 0 for name in names + ["ceph"])

          with subtest("the mesh's agent has every service's peers again each time it starts anew"):
              gamma.succeed("systemctl start --no-block " + " ".join(f"{name}.service" for name in names))
              all_told("agent")
              for turn in range(25):
                  gamma.succeed("systemctl restart idr-mesh-agent.service")
                  try:
                      retry(lambda _: snapshots(), timeout_seconds=45)
                  except Exception:
                      print(f"turn {turn}")
                      for question in [
                          "ls -l /run/idr-mesh-agent/registered /run/idr-mesh-agent/peers /run/idr-mesh-netd",
                          "ps -o pid,ppid,stat,etime,wchan:20,args --ppid $(systemctl show -P MainPID idr-mesh-agent)",
                          "ps -eLo pid,tid,stat,wchan:24,comm | grep -i mesh",
                          "ss -tnp | grep -i mesh",
                          "touch /run/idr-mesh-netd/x.json; mv /run/idr-mesh-netd/x.json /run/idr-mesh-netd/y.json; rm /run/idr-mesh-netd/y.json; sleep 5; ls -l /run/idr-mesh-agent/peers",
                          "journalctl --no-pager -u idr-mesh-agent -u idr-mesh-netd -u idr-etcd-proxy-main | tail -n 200",
                      ]:
                          print(gamma.execute(question)[1])
                      raise
        '';
    };
  };
}
