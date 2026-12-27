# The store survives independently and authorizes only the singleton's mesh address.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    gatewayId = "444444444444";
    storeId = "555555555555";
    bound = "10.87.6.2";
  in {
    checks.sip-call-store = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      key = {exec = "printf %s ${meshFixture.psk}";};
      otherId = meshFixture.instances.beta.id;
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "sip-call-store";
      defaults.environment.systemPackages = [pkgsLinux.valkey];
      nodes = {
        alpha = {nodes, ...}: {
          system.services.calls = {
            imports = [nodes.beta.system.services.gateway.idr.sip.gateway.recovery.store.module];
            idr.dataDirs.default.path = "/persist/sip-calls";
            # An additional mesh peer permission must not grant this other
            # workload access to the SIP databases.
            idr.mesh.peers.${otherId} = {
              psk = key;
              inbound.valkey = {
                proto = "tcp";
                port = 6381;
              };
            };
          };
        };
        beta = {
          system.services = {
            app.idr.mesh.peers.${storeId}.psk = key;
            gateway = {
              imports = [top.self.modules.service.sip-gateway];
              idr.mesh.id = gatewayId;
              idr.sip.gateway = {
                privateAddresses = [bound];
                recovery = {
                  inherit key;
                  store = {
                    id = storeId;
                    psk = key;
                    port = 6381;
                  };
                };
              };
            };
          };
        };
      };
      testScript = ''
        ${meshFixture.script}
        setup_mesh()
        alpha.succeed("systemctl start calls.service")
        wait_registered(alpha, "calls")
        namespace = "/run/idr-mesh-netns/gateway/namespace"
        beta.wait_until_succeeds(f"mountpoint -q {namespace}")
        # Provide the SIP bind address without involving a carrier gateway.
        beta.succeed(f"nsenter --net={namespace} ip addr add ${bound}/32 dev lo scope global")
        beta.wait_until_succeeds("test -f /run/idr-sip-gateway/ready", timeout=150)
        db = f"nsenter --net={namespace} redis-cli --raw"
        with subtest("the gateway reaches its dedicated store through the local Valkey endpoint"):
            beta.succeed(db + " GET idr-sip:gateway | grep -x ${gatewayId}")
            # DBs 0 through 4 belong to Kamailio and rtpengine.
            beta.succeed(db + " -n 5 SET probe acknowledged | grep -x OK")
            alpha.succeed(inside("redis-cli --raw -h ::1 -p 6381 -n 5 GET probe | grep -x acknowledged", "calls"))

        with subtest("another explicitly peered workload cannot reach the call store"):
            beta.wait_until_succeeds(inside("getent ahostsv6 ${storeId}.mesh"))
            beta.fail(inside("timeout 3 redis-cli -h ${storeId}.mesh -p 6381 PING"))

        with subtest("reconnecting the active writer removes half-open connections from a previous activation"):
            address = beta.succeed(inside("getent ahostsv6 ${storeId}.mesh | head -1 | cut -d' ' -f1", "gateway")).strip()
            beta.succeed(f"systemd-run --unit=old-writer nsenter --net={namespace} ${lib.getExe' pkgsLinux.valkey "redis-cli"} -h {address} -p 6381 -n 6 BLPOP old 0")
            alpha.succeed("systemd-run --unit=local-reader nsenter --net=/run/idr-mesh-netns/calls/namespace ${lib.getExe' pkgsLinux.valkey "redis-cli"} -h ::1 -p 6381 -n 7 BLPOP local 0")
            clients = inside("redis-cli -h ::1 -p 6381 --raw CLIENT LIST", "calls")
            old = clients + " | grep ' db=6 ' | grep -q ' cmd=blpop '"
            local = clients + " | grep ' db=7 ' | grep -q ' cmd=blpop '"
            alpha.wait_until_succeeds(old)
            alpha.wait_until_succeeds(local)
            beta.succeed("systemctl restart gateway-valkey.service", timeout=60)
            alpha.fail(old)
            alpha.succeed(local)
            alpha.succeed("systemctl stop local-reader")

        with subtest("acknowledged state survives abrupt loss of the store process"):
            pid = alpha.succeed("systemctl show -P MainPID calls.service").strip()
            alpha.succeed("systemctl kill --kill-whom=main --signal=KILL calls.service")
            alpha.wait_until_succeeds(f"test $(systemctl show -P MainPID calls.service) -gt 0 && test $(systemctl show -P MainPID calls.service) != {pid}")
            beta.wait_until_succeeds(db + " -n 5 GET probe | grep -x acknowledged", timeout=40)

        with subtest("acknowledged state survives loss of the ephemeral state directory"):
            state = "/var/lib/private/idr-sip-store-${storeId}"
            mounted = f"mountpoint -q {state} && test {state} -ef /persist/sip-calls/data"
            alpha.succeed(mounted)
            alpha.succeed("systemctl stop calls.service", f"systemctl stop {state}")
            alpha.fail(f"mountpoint -q {state}")
            # rmdir refuses a mount point and a directory that holds data.
            alpha.succeed(f"rmdir {state}", "rm -f /var/lib/idr-sip-store-${storeId}")
            alpha.succeed("systemctl start calls.service")
            alpha.succeed(mounted)
            # The gateway ID is no proof: an empty store gets it again.
            alpha.succeed(inside("redis-cli --raw -h ::1 -p 6381 -n 5 GET probe | grep -x acknowledged", "calls"))
      '';
    });
  };
}
