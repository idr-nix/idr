# Two controllers share one declaration. An application uses a separate
# API key to manage its own trunks and dispatch rules in the same cluster.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    mediaId = "444444444444";
    writerId = "555555555555";
    writers = ["provisioner" "standby"];
    value = text: {exec = "printf %s ${lib.escapeShellArg text}";};
    appSecret = builtins.hashString "sha256" "application";
    empty = {
      inboundTrunks = {};
      outboundTrunks = {};
      dispatchRules = {};
    };
    routes = room: password: {
      inboundTrunks = {
        carrier = {
          numbers = ["+12025550100"];
          auth_username = "gateway";
          auth_password = password;
        };
        partner.numbers = ["+12025550101"];
      };
      outboundTrunks.dial = {
        address = "${room}.example.test";
        numbers = ["+12025550100"];
      };
      dispatchRules.calls = {
        trunks = ["carrier"];
        rule.dispatch_rule_direct.room_name = room;
      };
    };
    deploy = desired: {
      configuration.system.services = lib.genAttrs writers (_: {config, ...}: {
        idr.secrets.password = lib.mkForce (value "secret-office");
        idr.livekit-sip.resources = lib.mapAttrs (_: lib.mkForce) (desired config.idr.secrets.password);
      });
    };
  in {
    checks.livekit-sip-resources = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      psk = value meshFixture.psk;
    in {
      name = "livekit-sip-resources";
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      nodes.alpha.system.services = {
        store = {
          imports = [top.self.modules.service.valkey];
          idr.mesh.id = "666666666666";
          idr.dataDirs.default.path = "/srv/store";
          idr.valkey.clients.media = {
            meshId = mediaId;
            inherit psk;
            passwords = [(value "test-media-password")];
          };
        };
        media = {config, ...}: let
          store = config.idr.valkey-client.media;
        in {
          imports = [
            top.self.modules.service.livekit
            nodes.alpha.system.services.store.idr.valkey.clients.media.module
          ];
          idr.mesh.id = mediaId;
          idr.secrets.application = value appSecret;
          idr.livekit.settings = {
            keys.application = config.idr.secrets.application;
            prometheus.port = 6789;
            redis = {
              address = "${store.host}:${toString store.port}";
              username = store.user;
              password = store.password;
            };
          };
          idr.livekit.clients.routes = {
            meshId = writerId;
            inherit psk;
            apiSecret = value (builtins.hashString "sha256" "routes");
          };
        };
      };
      nodes.beta = {
        system.services = lib.genAttrs writers (_: {config, ...}: {
          imports = [
            top.self.modules.service.livekit-sip-resources
            nodes.alpha.system.services.media.idr.livekit.clients.routes.module
          ];
          idr.mesh.id = writerId;
          idr.secrets.password = value "secret-lobby";
          idr.livekit-sip.resources =
            routes "lobby" config.idr.secrets.password
            // {
              inherit (config.idr.livekit-client.routes) url apiKey apiSecret;
              interval = 3;
            };
        });
        specialisation = {
          updated = deploy (routes "office");
          collision = deploy (password:
            routes "office" password
            // {
              prune = true;
              outboundTrunks.outside = {
                address = "other.example.test";
                numbers = ["+12025550103"];
              };
            });
          retained = deploy (_: empty);
          removed = deploy (_: empty // {prune = true;});
        };
      };

      testScript = ''
        ${meshFixture.script}
        writers = json.loads('${builtins.toJSON writers}')

        def sip(args):
            return alpha.succeed(inside(
                "${guest.coreutils}/bin/env HOME=/tmp ${lib.getExe guest.livekit-cli} "
                f"--url 'http://[::1]:7880' --api-key application --api-secret ${appSecret} sip {args}", "media"
            ))

        def inventory(kind):
            items = json.loads(sip(f"{kind} list --json")).get("items", [])
            named = {item["name"]: item for item in items}
            assert len(named) == len(items), items
            return named

        def writes():
            metrics = alpha.succeed(inside("curl -gfsS http://[::1]:6789/metrics", "media")
                + """ | grep -E '^livekit_node_twirp_request_status.*method="(Create|Update|Delete)SIP'""")
            return sum(int(float(row.split()[-1])) for row in metrics.splitlines())

        def deploy(name):
            beta.succeed(f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test", timeout=90)

        def reported(message):
            beta.wait_until_succeeds(f"journalctl -u provisioner -u standby --grep '{message}'", timeout=60)

        def managed(room):
            carrier = inventory("inbound")["carrier"]
            dial = inventory("outbound")["dial"]
            calls = inventory("dispatch")["calls"]
            assert carrier["authPassword"] == f"secret-{room}"
            assert dial["address"] == f"{room}.example.test"
            assert calls["rule"]["dispatchRuleDirect"]["roomName"] == room
            assert calls["trunkIds"] == [carrier["sipTrunkId"]]
            return carrier["sipTrunkId"], dial["sipTrunkId"], calls["sipDispatchRuleId"]

        def application():
            return {kind: inventory(kind)["outside"] for kind in ("inbound", "outbound", "dispatch")}

        start_all()
        alpha.wait_for_unit("media.service")
        for writer in writers:
            beta.wait_for_unit(f"{writer}.service")

        with subtest("replicas create each object once, and handover causes no writes"):
            reported("reconciled")
            original = managed("lobby")
            lease = "jq -e .held /run/idr-mesh/leases/livekit-sip-resources.json"
            primary = next(w for w in writers if beta.execute(inside(lease, w))[0] == 0)
            other = next(w for w in writers if w != primary)
            ledger = "/run/idr-mesh/shared/${writerId}/livekit-sip-ids.json"
            ids = json.loads(beta.succeed(inside(f"cat {ledger}", primary)))["value"]
            assert (ids["inboundTrunks"]["carrier"], ids["outboundTrunks"]["dial"], ids["dispatchRules"]["calls"]) == original
            beta.succeed(f"systemctl stop {primary}")
            beta.wait_until_succeeds(inside(lease, other), timeout=60)
            beta.wait_until_succeeds(f"journalctl -u {other} --grep reconciled", timeout=60)
            assert writes() == 4
            beta.succeed(f"systemctl start {primary}")

        with subtest("a deployment updates managed IDs in place beside an application's resources"):
            sip("inbound create --name outside --numbers +12025550102")
            outside = inventory("inbound")["outside"]["sipTrunkId"]
            sip("outbound create --name outside --numbers +12025550102 --address outside.example.test")
            sip(f"dispatch create --name outside --trunks {outside} --direct support")
            before = application()
            deploy("updated")
            retry(lambda _: inventory("dispatch")["calls"]["rule"]["dispatchRuleDirect"]["roomName"] == "office", timeout_seconds=60)
            assert managed("office") == original
            assert application() == before

        with subtest("a colliding name grants no ownership and stops the pass before pruning"):
            count = writes()
            deploy("collision")
            reported("collision")
            assert writes() == count and application() == before
            assert managed("office") == original

        with subtest("removing declarations preserves managed IDs by default"):
            deploy("retained")
            beta.wait_until_succeeds(
                "journalctl " + " ".join(
                    "_SYSTEMD_INVOCATION_ID=" + beta.succeed(f"systemctl show -p InvocationID --value {w}").strip()
                    for w in writers
                ) + " --grep 'reconciled'",
                timeout=60,
            )
            assert writes() == count and application() == before
            assert managed("office") == original

        with subtest("pruning protects a managed trunk referenced by a foreign rule"):
            partner = inventory("inbound")["partner"]
            sip(f"dispatch create --name external --trunks {partner['sipTrunkId']} --direct help")
            reference = inventory("dispatch")["external"]
            deploy("removed")
            reported("referenced")
            assert set(inventory("inbound")) == {"outside", "partner"}
            assert inventory("inbound")["partner"] == partner
            assert inventory("dispatch")["external"] == reference
            sip(f"dispatch delete {reference['sipDispatchRuleId']}")
            retry(lambda _: all(set(inventory(kind)) == {"outside"} for kind in before), timeout_seconds=60)
            assert application() == before
      '';
    });
  };
}
