# Part of mesh-physical. Give the uplink the lowest stratum so that it
# would beat the other sources without the priority policy.
{
  top,
  lib,
  pkgs,
  meshFixture,
  nodes,
}: let
  time = top.self.modules.service.time;
  chrony = pkgs.pkgsLinux.chrony;
  gateway = {
    imports = [time];
    idr.mesh.id = "444444444444";
    idr.time = {
      setClock = false;
      uplink = false;
      extraConfig = "local stratum 7";
      clients.workers = {
        meshId = "555555555555";
        psk.exec = "printf %s ${meshFixture.psk}";
      };
    };
    systemd.service.wantedBy = lib.mkOverride 900 [];
  };
  outside = last: stratum: extra: {
    wantedBy = ["multi-user.target"];
    after = ["network.target"];
    serviceConfig = {
      Type = "notify";
      ExecStart = lib.escapeShellArgs ([
          "${chrony}/bin/chronyd"
          "-d"
          "-x"
          "pidfile /run/test-ntp-${last}.pid"
          "cmdport 0"
          "bindcmdaddress /"
          "bindaddress 192.168.1.${last}"
          "allow 192.168.1.2"
          "local stratum ${stratum}"
        ]
        ++ extra);
      Restart = "on-failure";
    };
  };
in {
  fixture = {
    defaults.imports = [top.self.modules.nixos.time];
    nodes.alpha = {
      # Keep the test network's address as the source of outgoing requests.
      networking.interfaces.eth1.ipv4.addresses = lib.mkAfter (map (last: {
        address = "192.168.1.${last}";
        prefixLength = 24;
      }) ["73" "74"]);
      networking.firewall.allowedUDPPorts = [123];
      networking.firewall.allowedTCPPorts = [4460];
      services.dnsmasq.settings.host-record = "uplink-clock.test,192.168.1.73";
      systemd.services.test-explicit = outside "73" "9" [];
      systemd.services.test-uplink = outside "74" "1" [];
      systemd.services.test-nts = lib.mkMerge [
        (outside "1" "3" ["ntsserverkey /run/nts.key" "ntsservercert /run/nts.crt"])
        {
          serviceConfig.ExecStartPre = "${lib.getExe pkgs.pkgsLinux.openssl} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=time.physical.test -addext subjectAltName=DNS:time.physical.test -keyout /run/nts.key -out /run/nts.crt";
        }
      ];
      system.services.time-gateway = gateway;
      system.services.time-replica = gateway;
    };
    nodes.beta = {
      imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
      systemd.network.networks."05-test-bridge".ntp = ["192.168.1.74"];
      system.services.clock = {
        imports = [time nodes.alpha.system.services.time-gateway.idr.time.clients.workers.module];
        # An NTS server that's offline must not hold up mesh or uplink time.
        idr.time.servers = ["192.168.1.73 minpoll 0 maxpoll 0" "192.168.1.76 nts"];
        idr.time.extraConfig = "ntstrustedcerts 1 /run/nts.crt";
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
      system.services.spare = {
        imports = [time];
        idr.time.setClock = false;
      };
      specialisation.migration.configuration = {
        systemd.network.networks."05-test-bridge".ntp = lib.mkForce ["uplink-clock.test"];
        system.services.clock.idr.time = {
          servers = lib.mkForce ["time.physical.test nts certset 1"];
          uplink = false;
        };
      };
    };
  };

  start = ''
    def chronyc(unit, flags="-nc"):
        return f"${chrony}/bin/chronyc {flags} -h /run/idr-time-{unit}/control "

    clock = chronyc("clock")
    def selected(address):
        beta.wait_until_succeeds(clock + f"sources | grep -F '^,*,{address},'", timeout=100)

    with subtest("a second instance learns the uplink without setting the clock"):
        beta.wait_until_succeeds(chronyc("spare") + "sources | grep -F '^,*,192.168.1.74,'", timeout=60)
        spare_invocation = beta.succeed("systemctl show -P InvocationID spare")
        beta.succeed("grep -Eq '^CapEff:[[:space:]]+0+$' /proc/$(systemctl show -P MainPID spare)/status")
        beta.fail("ip route get 192.168.1.74", "systemctl is-active systemd-timesyncd")

    with subtest("a private server sets the clock without etcd or a mesh gateway"):
        alpha.wait_for_unit("test-nts")
        certificate = alpha.succeed("cat /run/nts.crt")
        beta.succeed(f"printf '%s' '{certificate}' > /run/nts.crt")
        alpha.succeed("systemctl stop idr-etcd-main@alpha")
        beta.succeed("date --set='4 seconds ago'")
        assert int(alpha.succeed("date +%s")) - int(beta.succeed("date +%s")) >= 3
        beta.succeed("systemctl start clock.service")
        selected("192.168.1.73")
        assert beta.succeed(inside("ss -H -lun 'sport = :123'", "clock")) == ""
        beta.fail(clock + "sources | grep -F ',192.168.1.74,'")
        beta.wait_until_succeeds("timedatectl show -p NTPSynchronized | grep '=yes'")
        assert abs(int(alpha.succeed("date +%s")) - int(beta.succeed("date +%s"))) <= 1
        beta.wait_until_succeeds("journalctl -b -u spare -o cat --grep 'Reset all sources'", timeout=15)
        beta.wait_until_succeeds(chronyc("spare") + "sources | grep -F '^,*,192.168.1.74,'")
        clock_invocation = beta.succeed("systemctl show -P InvocationID clock")
        alpha.fail("systemctl is-active idr-etcd-main@alpha")
        alpha.succeed("systemctl start idr-etcd-main@alpha")

    with subtest("mesh, configured servers and uplink take over in both directions"):
        alpha.succeed("systemctl start time-gateway.service")
        assert alpha.succeed(inside("ss -H -lun 'sport = :123'", "time-gateway"))
        peers = inside("getent ahostsv6 444444444444.mesh", "clock") + " | grep STREAM"
        address = beta.wait_until_succeeds(peers).split()[0]
        selected(address)
        alpha.succeed("systemctl stop time-gateway")
        selected("192.168.1.73")

        alpha.succeed("systemctl start time-gateway time-replica")
        replica = beta.wait_until_succeeds(peers + f" | grep -vF '{address}'").split()[0]
        for server in [address, replica]:
            beta.wait_until_succeeds(clock + f"sources | grep -F ',{server},'")
        alpha.succeed("systemctl stop test-explicit")
        alpha.succeed("systemctl stop time-gateway")
        selected(replica)
        # Remove the last reference while no configured server is usable.
        beta.wait_until_succeeds(clock + "selectdata -a | grep -E '^[MS],192[.]168[.]1[.]73,'", timeout=30)
        alpha.succeed("systemctl stop time-replica")
        selected("192.168.1.74")
        for server in [address, replica]:
            beta.fail(clock + f"sources | grep -F ',{server},'")
        beta.wait_until_succeeds("grep -Fx 'idr_time_synchronised 1' /run/idr-telemetry/files/spare/time.prom")
        alpha.succeed("systemctl start test-explicit")
        beta.wait_until_succeeds(clock + "sources | grep -F ',192.168.1.73,'")
        beta.wait_until_fails(clock + "sources | grep -F ',192.168.1.74,'", timeout=30)
        selected("192.168.1.73")
        alpha.succeed("systemctl start time-gateway")
        selected(address)
        assert beta.succeed("systemctl show -P InvocationID clock") == clock_invocation
  '';
  switched = ''
    with subtest("switching to an authenticated upstream leaves mesh time running"):
        beta.wait_until_succeeds(chronyc("clock", "-n") +
                                 "ntpdata 192.168.1.1 | grep -E '^Authenticated +: Yes'", timeout=60)
        beta.fail(clock + "sources | grep -E ',192[.]168[.]1[.]7[34],'")
        selected(address)
        assert beta.succeed("systemctl show -P InvocationID clock") == clock_invocation
    with subtest("the second instance follows a switch from an uplink IP to a hostname in place"):
        beta.wait_until_succeeds(chronyc("spare") + "sources | grep -F '^,*,192.168.1.73,'", timeout=60)
        beta.succeed(chronyc("spare", "-Nc") + "sources | grep -F '^,*,uplink-clock.test,'")
        assert queries("uplink-clock.test")
        beta.fail(chronyc("spare") + "sources | grep -F ',192.168.1.74,'")
        assert beta.succeed("systemctl show -P InvocationID spare") == spare_invocation
  '';
}
