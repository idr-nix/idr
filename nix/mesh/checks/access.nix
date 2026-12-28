top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mesh-access = pkgs.testers.runNixOSTest ({
      config,
      meshFixture,
      ...
    }: let
      # The operator's public outputs. The second declaration uses the
      # successor that the original controller already trusts.
      original = ./fixtures/access.enc.json;
      expanded = ./fixtures/access-next.enc.json;
      authority = sopsFile:
        top.idr-lib.meshAuthority (top.idr-lib.secretFrom "signer" {
          inherit sopsFile;
          generate.ssh.type = "ed25519";
        });
      enrollment = file: {
        authority = authority file;
        machine = "bbbbbbbbbbbb";
      };
      enrolled = config.nodes.beta.specialisation.signed.configuration;
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "mesh-access";
      defaults = {
        virtualisation.writableStore = true;
        system.services.app.systemd.service.wantedBy = ["multi-user.target"];
      };
      nodes.alpha.specialisation.controller.configuration = {config, ...}: let
        rbac = meshFixture.rbac {
          alpha = config;
          beta = enrolled;
        };
      in {
        # Controllers in a separate network namespace cannot use the host's nscd.
        systemd.services.idr-etcd-rbac-main.serviceConfig.InaccessiblePaths = ["-/run/nscd"];
        idr.etcd.clusters.main.rbac = {
          mesh.authority = authority original;
          roles = lib.mkForce rbac.roles;
          users = lib.mkForce rbac.users;
        };
      };
      nodes.beta.specialisation = {
        signed.configuration.idr.mesh.etcd.main.authorization = enrollment original;
        expanded.configuration = {
          idr.mesh.etcd.main.authorization = enrollment expanded;
          system.services.extra =
            lib.recursiveUpdate (meshFixture.mkService {
              id = "444444444444";
              peers = ["555555555555"];
              body = "extra";
            }) {
              systemd.service.wantedBy = ["multi-user.target"];
            };
        };
      };

      testScript =
        meshFixture.script
        + ''
          import shlex

          controller = "idr-etcd-rbac-main.service"
          access = f"/idr/mesh/{mesh_prefix}/access/"
          own = access + "bbbbbbbbbbbb/"
          user = etcd + "--user=mesh-beta:public-test-mesh-beta "
          extra = scope + "444444444444/"
          peer = scope + "555555555555/"

          def switch(machine, name):
              machine.succeed(f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test", timeout=120)

          def invocations(machine, *units):
              ids = machine.succeed("systemctl show -P InvocationID " + " ".join(units)).split()
              assert len(ids) == len(units), (units, ids)
              return ids

          def denied(command):
              output = beta.fail(user + command + " 2>&1")
              assert "permission denied" in output.lower(), output

          def accepted(predicate):
              alpha.wait_until_succeeds(admin + f"get {own}accepted --print-value-only | jq -e '{predicate}'", timeout=60)

          def rejected(envelope):
              body = shlex.quote(json.dumps(envelope))
              revision = json.loads(beta.succeed(user + f"put {own}request {body} -w json"))["header"]["revision"]
              marker = f"Mesh access mesh-beta revision {revision}: rejected:"
              alpha.wait_until_succeeds(f"journalctl -b -u {controller} -o cat | grep -F '{marker}'", timeout=30)

          def published():
              return json.loads(alpha.succeed(admin + f"get {own}request --print-value-only"))

          def registered():
              beta.wait_for_unit("extra.service")
              wait_registered(beta, "extra")
              beta.wait_until_succeeds(user + f"get {extra}instances/ --prefix -w json | jq -e '.count == 1'", timeout=30)
              beta.wait_until_succeeds(user + f"get {peer} --prefix", timeout=30)
              denied(f"put {peer}probe value")
              denied(f"get {scope} --prefix")

          setup_mesh()
          with subtest("an upgraded agent can wait for controller enrollment"):
              switch(beta, "signed")
              beta.wait_until_succeeds("journalctl -b -u idr-mesh-agent.service -o cat | grep -F 'Waiting for permission to publish mesh access'", timeout=30)
              denied(f"get {own}request")
              alpha.wait_until_succeeds(request("beta"), timeout=30)
              beta.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=120)

          with subtest("adopt the running machine before it has an access publisher"):
              denied(f"get {extra} --prefix")
              unaffected = ("app", "idr-mesh-agent", "idr-etcd-main@alpha")
              local = invocations(alpha, *unaffected)
              existing = invocations(beta, "app", "idr-mesh-agent")
              switch(alpha, "controller")
              alpha.wait_for_unit(controller)
              assert invocations(alpha, *unaffected) == local
              started = invocations(alpha, controller)
              beta.succeed(user + f"get {scope}333333333333/ --prefix")
              alpha.wait_until_succeeds(request("beta"), timeout=30)
              switch(beta, "signed")
              accepted(".grant.generation == 1")
              first = published()
              denied(f"put {access}aaaaaaaaaaaa/request invalid")
              denied(f"put {own}floor 42")
              denied(f"put {own}accepted invalid")

          with subtest("add a workload and a peer through the prepared signer without deploying the controller"):
              switch(beta, "expanded")
              registered()
              second = published()
              accepted(".grant.generation == 2")
              assert invocations(alpha, controller) == started
              assert invocations(beta, "app", "idr-mesh-agent") == existing

          with subtest("default rollback withdraws both the write and peer read grants"):
              switch(beta, "signed")
              accepted(".grant.generation == 1")
              beta.wait_until_fails(user + f"get {extra} --prefix", timeout=30)
              denied(f"get {extra} --prefix")
              beta.wait_until_fails(user + f"get {peer} --prefix", timeout=30)
              denied(f"get {peer} --prefix")
              switch(beta, "expanded")
              registered()
              assert invocations(alpha, controller) == started
              assert invocations(beta, "app", "idr-mesh-agent") == existing

          with subtest("reject an edited declaration and a valid one bound to another machine"):
              # Keep the agent from replacing the test requests during validation.
              beta.succeed("systemctl stop idr-mesh-agent.service")
              rejected({**second, "payload": second["payload"].replace("444444444444", "666666666666")})
              other = json.loads(alpha.succeed("jq -c .signer_access_unencrypted.declarations.aaaaaaaaaaaa ${original}"))
              rejected(other)
              denied(f"put {scope}222222222222/probe value")
              denied(f"put {scope}666666666666/probe value")
              beta.succeed(user + f"get {extra} --prefix")

          with subtest("a raised floor survives controller restart and a lower request"):
              alpha.succeed(admin + f"put {own}floor 2")
              accepted(".floorGeneration == 2")
              alpha.succeed(admin + f"put {own}floor 1", f"systemctl restart {controller}")
              rejected(first)
              accepted(".grant.generation == 2 and .floorGeneration == 2")
              beta.succeed(user + f"get {extra} --prefix")

          with subtest("rebuild from the deployed declaration after losing the control records and a permission"):
              alpha.succeed(f"systemctl stop {controller}",
                            admin + f"del {own} --prefix",
                            admin + f"role revoke-permission --prefix -- mesh-beta {extra}")
              denied(f"get {extra} --prefix")
              beta.succeed("systemctl start idr-mesh-agent.service")
              alpha.wait_until_succeeds(admin + f"get {own}request --print-value-only | jq -e .signature", timeout=60)
              alpha.succeed(f"systemctl start {controller}")
              accepted(".grant.generation == 2 and .floorGeneration == 0")
              beta.wait_until_succeeds(user + f"get {extra} --prefix", timeout=30)
              beta.succeed("systemctl start extra.service")
              registered()
              assert published() == second

          with subtest("enroll the machine again after etcd loses its user and role"):
              beta.succeed("systemctl stop idr-mesh-agent.service")
              alpha.succeed(f"systemctl stop {controller}",
                            admin + "user delete mesh-beta",
                            admin + "role delete mesh-beta",
                            admin + f"del {own} --prefix")
              alpha.fail(admin + "user get mesh-beta", admin + "role get mesh-beta")
              beta.succeed("systemctl start idr-mesh-agent.service")
              alpha.succeed(f"systemctl start {controller}")
              accepted(".grant.generation == 2")
              beta.succeed("systemctl start extra.service")
              registered()
              assert published() == second
              assert invocations(alpha, *unaffected) == local
        '';
    });
  };
}
