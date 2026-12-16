top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    # The members issue their certificates with an authority that
    # idr-update-certs made; the second file holds the one that replaced it.
    trust = top.idr-lib.certificateAuthority "etcd-ca" ./fixtures/authority.enc.json;
    replacedTrust = top.idr-lib.certificateAuthority "etcd-ca" ./fixtures/authority-replaced.enc.json;
    replaced.configuration = {config, ...}: {
      system.services."idr-etcd-main@${config.networking.hostName}".idr.etcd.ca = top.idr-lib.certificate {
        name = "etcd-ca";
        sopsFile = ./fixtures/authority-replaced.enc.json;
      };
    };
    # Members and proxies write metrics only on a machine with a collector.
    collector = lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;};
    # m1 has a persistently slow disk. On m2 just one write stalls.
    memberAlerts = let
      labelled = extra: metric: machine: values: {
        series = ''${metric}{source="idr-etcd-main@alpha", machine="${machine}"${extra}}'';
        inherit values;
      };
      series = labelled "";
      synced = le: labelled '', le="${le}"'' "etcd_disk_wal_fsync_duration_seconds_bucket";
      logins = labelled '', grpc_method="Authenticate", grpc_code="OK"'' "grpc_server_handled_total";
      up = labelled '', endpoint="etcd"'' "up";
      firingWith = labels: alertname: summary: {
        inherit alertname;
        eval_time = "25m";
        exp_alerts = [
          {
            exp_labels =
              {
                source = "idr-etcd-main@alpha";
                machine = "m1";
              }
              // labels;
            exp_annotations.summary = summary;
          }
        ];
      };
      firing = firingWith {};
    in {
      interval = "1m";
      input_series = [
        (up "m1" "0x25")
        (up "m2" "1x25")
        (series "etcd_server_has_leader" "m1" "0x25")
        (series "etcd_server_has_leader" "m2" "1x25")
        (series "etcd_server_leader_changes_seen_total" "m1" "0+1x25")
        (series "etcd_server_leader_changes_seen_total" "m2" "0x9 1x15")
        (series "etcd_mvcc_db_total_size_in_bytes" "m1" "80x24 99")
        (series "etcd_mvcc_db_total_size_in_bytes" "m2" "79x25")
        (series "etcd_server_quota_backend_bytes" "m1" "100x25")
        (series "etcd_server_quota_backend_bytes" "m2" "100x25")
        (synced "0.512" "m1" "0x25")
        (synced "8.192" "m1" "0+60x25")
        (synced "+Inf" "m1" "0+60x25")
        (synced "0.256" "m2" "0+60x23 1439 1499")
        (synced "8.192" "m2" "0+60x23 1439 1499")
        (synced "+Inf" "m2" "0+60x25")
        (logins "m1" "0+600x25")
        (logins "m2" "0+6x25")
      ];
      alert_rule_test = [
        (firingWith {endpoint = "etcd";} "IdrEtcdDown" "The collector cannot reach etcd member idr-etcd-main@alpha on m1.")
        (firing "IdrEtcdNoLeader" "The etcd member idr-etcd-main@alpha on m1 has no leader, so its cluster takes no writes through it.")
        (firing "IdrEtcdSlowDisk" "One write in a hundred of etcd member idr-etcd-main@alpha on m1 takes over half a second to reach its disk, which delays every write of its cluster.")
        (firingWith {machine = "m2";} "IdrEtcdDiskStall" "A log write on etcd member idr-etcd-main@alpha on m2 took over eight seconds to reach disk. Clients may have lost their leases.")
        (firing "IdrEtcdLoginRate" "The etcd member idr-etcd-main@alpha on m1 serves 10 logins a second, each of which costs it a password hash, as when a client logs in for every request.")
        (firing "IdrEtcdLeaderChanges" "The etcd member idr-etcd-main@alpha on m1 saw 15 leader changes in 15 minutes: its disk, its network or its machine is too slow for the election timeout.")
        (firing "IdrEtcdQuotaNear" "The database of etcd member idr-etcd-main@alpha on m1 uses 99% of its quota. At the limit etcd stops accepting writes.")
      ];
    };
  in {
    checks.etcd-proxy = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./auth-fixture.nix {
          inherit top;
          authority = true;
        })
      ];
      name = "etcd-proxy";
      nodes.alpha = {
        imports = [collector ./alert-tests.nix ../../secrets/checks/fixtures/alert-tests.nix];
        environment.systemPackages = [pkgs.openssl];
        system.services."idr-etcd-main@alpha".idr.telemetry.alerts.idr-etcd-member.tests = [memberAlerts];
        system.services."idr-etcd-main@alpha".idr.etcd.settings.auth-token-ttl = 15;
        specialisation = {inherit replaced;};
      };
      nodes.beta = {
        system.services."idr-etcd-main@beta".idr.etcd.settings.auth-token-ttl = 15;
        specialisation = {inherit replaced;};
      };
      nodes.gamma = {
        system.services."idr-etcd-main@gamma".idr.etcd.settings.auth-token-ttl = 15;
        specialisation = {inherit replaced;};
      };
      nodes.proxy = {
        imports = [collector ./alert-tests.nix];
        environment.systemPackages = [pkgs.openssl];
        specialisation.replaced.configuration.idr.etcd.proxy.application.caCert = lib.mkForce replacedTrust;
        idr.etcd.proxy.application = {
          endpoints = [
            {
              domain = "etcd-alpha.example.test";
              ip = "192.168.1.1";
            }
            {
              domain = "etcd-beta.example.test";
              ip = "192.168.1.2";
            }
            {
              domain = "etcd-gamma.example.test";
              ip = "192.168.1.3";
            }
          ];
          caCert = trust;
        };
      };
      testScript = {nodes, ...}: let
        etcdMetrics = nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources."idr-etcd-main@alpha".metrics.etcd;
      in ''
        import ipaddress
        import json
        import time

        start_all()
        for name, machine in [("alpha", alpha), ("beta", beta), ("gamma", gamma)]:
            machine.wait_for_unit(f"idr-etcd-main@{name}.service")
        alpha.wait_until_succeeds("test $(systemctl show idr-etcd-rbac-main -P SubState) = exited")
        proxy.wait_for_unit("idr-etcd-proxy-application.service")
        local = "env -u ETCDCTL_CACERT ETCDCTL_ENDPOINTS=http://application.etcd.internal:1023 etcdctl "
        application = local + "--user=application:public-test-application "
        retired = local + "--user=retired:public-test-application "
        admin = "ETCDCTL_ENDPOINTS=https://etcd-alpha.example.test:2379 etcdctl --user=root:public-test-root "

        def assert_denied(command, reason):
            output = proxy.fail(command + " 2>&1")
            assert reason in output, output

        with subtest("use the documented local IPv6 proxy with application credentials"):
            address = proxy.succeed("getent ahostsv6 application.etcd.internal | head -1 | awk '{print $1}'").strip()
            assert ipaddress.ip_address(address).version == 6
            proxy.wait_until_succeeds(application + "put /application/proxy via-local-proxy")
            assert alpha.succeed(
                "etcdctl --user=application:public-test-application get /application/proxy --print-value-only"
            ).strip() == "via-local-proxy"
            assert proxy.succeed(application + "get /application/proxy --print-value-only").strip() == "via-local-proxy"
            proxy.fail(local + "get /application/proxy")
            proxy.fail(application + "put /outside-application denied")

        with subtest("the collector reads etcd's own metrics of the member, on its loopback alone"):
            alpha.succeed(admin + "get /application/proxy")
            scrape = "ip netns exec telemetry-collector ${lib.getExe pkgs.curl} --fail --silent --show-error --max-time 5 http://${etcdMetrics.address}${etcdMetrics.path}"
            metrics = alpha.wait_until_succeeds(scrape, timeout=30).splitlines()
            assert "etcd_server_has_leader 1" in metrics, metrics
            assert any(line.startswith("etcd_mvcc_db_total_size_in_bytes ") for line in metrics), metrics
            assert any(line.startswith("etcd_server_leader_changes_seen_total ") for line in metrics), metrics
            for bound in ("8.192", "+Inf"):
                assert any(line.startswith(f'etcd_disk_wal_fsync_duration_seconds_bucket{{le="{bound}"}} ') for line in metrics), metrics
            assert "etcd_server_quota_backend_bytes 8.589934592e+09" in metrics, metrics
            logins = [line for line in metrics if line.startswith('grpc_server_handled_total{grpc_code="OK",grpc_method="Authenticate"')]
            assert len(logins) == 1 and float(logins[0].split()[-1]) > 0, logins
            assert "127.0.0.1:2381" in alpha.succeed("ip netns exec 'idr-etcd-main@alpha' ss -Hltn 'sport = :2381'")

        with subtest("measure when the certificates among a machine's secrets expire"):
            metrics = alpha.wait_until_succeeds("grep -v '^#' /run/idr-telemetry/files/idr-secrets/certificates.prom", timeout=60)
            end = int(alpha.succeed("date -d \"$(openssl x509 -noout -enddate -in /run/secrets/alpha-cert | cut -d= -f2)\" +%s"))
            assert f'idr_secret_certificate_expiry_seconds{{secret="alpha-cert"}} {end}' in metrics, metrics
            assert "alpha-cert-key" not in metrics, metrics

        with subtest("replace the cluster's certificate authority on members and clients in any order"):
            first, second = "${trust}", "${replacedTrust}"
            switch = "/run/current-system/specialisation/replaced/bin/switch-to-configuration test"
            members = [("alpha", alpha), ("beta", beta), ("gamma", gamma)]
            remembered = "/var/lib/idr-etcd-trust/idr-etcd-proxy-application/remembered.pem"
            settle = "systemctl start idr-etcd-trust-proxy-application.service"
            read = application + "get /application/proxy --print-value-only | grep -Fx via-local-proxy"

            def health(authority):
                # A new connection to every member, trusting that authority alone.
                return f"ETCDCTL_CACERT={authority} etcdctl --user=root:public-test-root endpoint health"

            def main_pid(machine, unit):
                return machine.succeed(f"systemctl show {unit} --property=MainPID --value").strip()

            running = {name: main_pid(machine, f"idr-etcd-main@{name}.service") for name, machine in members}
            proxy.succeed(health(first))
            proxy.fail(health(second))
            # Each member issued its certificate itself, for a week.
            served = "openssl s_client -connect etcd-alpha.example.test:2379 </dev/null 2>/dev/null | openssl x509 -noout -checkend {}"
            proxy.succeed(served.format(6 * 86400))
            proxy.fail(served.format(8 * 86400))
            expiry = float(alpha.succeed("grep -oP 'idr_etcd_certificate_expiry_seconds\\{member=\"main@alpha\"\\} \\K[0-9]+' '/var/lib/idr-etcd-tls/main@alpha.prom'"))
            assert 6 * 86400 < expiry - time.time() < 8 * 86400, expiry

            # Two members first: clients that trust the replaced authority
            # still reach them, through its signature on the new one.
            for name, machine in members[:2]:
                machine.succeed(switch, timeout=180)
            proxy.wait_until_succeeds(health(first), timeout=60)
            proxy.fail(health(second))
            # The client says through how many replacements it accepts them.
            proxy.succeed(settle)
            assert 'idr_etcd_trust_cross_certificates{client="idr-etcd-proxy-application.service"} 1' in proxy.succeed("cat /run/idr-etcd-trust-proxy-application/metrics.prom")
            proxy.succeed(read)

            # Then the client, which goes on trusting what the third member
            # still has.
            proxy.succeed(switch, timeout=180)
            proxy.wait_until_succeeds(read, timeout=60)
            proxy.succeed(f"test -s {remembered}", settle, f"test -s {remembered}")
            # It says so: one authority remembered, and none needed between
            # it and what a member serves.
            metrics = proxy.succeed("cat /run/idr-etcd-trust-proxy-application/metrics.prom")
            assert 'idr_etcd_trust_remembered{client="idr-etcd-proxy-application.service"} 1' in metrics, metrics
            assert 'idr_etcd_trust_cross_certificates{client="idr-etcd-proxy-application.service"} 0' in metrics, metrics
            assert 'idr_etcd_trust_refused_endpoints{client="idr-etcd-proxy-application.service"} 0' in metrics, metrics
            # The proxy itself accepts the third member: started with the others out
            # of reach, it serves through that one alone.
            away = ["192.168.1.1/32", "192.168.1.2/32"]
            proxy.succeed(*[f"ip route add unreachable {address}" for address in away])
            proxy.succeed("systemctl restart idr-etcd-proxy-application.service")
            try:
                proxy.wait_until_succeeds(read, timeout=90)
            finally:
                proxy.succeed(*[f"ip route del unreachable {address}" for address in away])
            proxy.wait_until_succeeds(read, timeout=60)
            restarted = main_pid(proxy, "idr-etcd-proxy-application.service")

            # Once the last member has it too, the client forgets the
            # replaced authority and restarts with the new one alone.
            gamma.succeed(switch, timeout=180)
            proxy.wait_until_succeeds(health(second), timeout=60)
            proxy.succeed(settle, f"test ! -e {remembered}")
            proxy.succeed(f"cmp /var/lib/idr-etcd-trust/idr-etcd-proxy-application/trust.pem {second}")
            proxy.wait_until_succeeds(read, timeout=60)
            assert main_pid(proxy, "idr-etcd-proxy-application.service") != restarted
            # No member restarted for any of it.
            for name, machine in members:
                assert main_pid(machine, f"idr-etcd-main@{name}.service") == running[name], name

        with subtest("keep the certificate and its authority when a new authority forbids the name"):
            digest = "sha256sum /var/lib/idr-etcd-tls/main@alpha/{served/*,state/ca.pem,state/ca.key,state/cross/*}"
            before = alpha.succeed(digest)
            alpha.succeed(
                "${lib.getExe pkgs.openssl} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -subj /CN=forbidding "
                "-addext 'nameConstraints=critical,permitted;DNS:other.example.test' -keyout /run/forbidding.key -out /run/forbidding.pem",
                f"sed 's#{second}#/run/forbidding.pem#g; s#^LoadCredential=authority:.*#LoadCredential=authority:/run/forbidding.key#' "
                "'/etc/systemd/system/idr-etcd-tls-renew-main@alpha.service' > /run/systemd/system/forbidden.service",
            )
            alpha.fail("systemctl start forbidden.service")
            alpha.succeed("journalctl -u forbidden.service | grep -F 'permitted subtree violation'")
            assert alpha.succeed(digest) == before
            alpha.succeed("systemctl start 'idr-etcd-tls-renew-main@alpha.service'")
            proxy.succeed(health(second))

        with subtest("authorize serializable reads after an authorized caller warms the proxy"):
            query = "get /application/ --prefix --print-value-only"
            # The upstream proxy also caches successful linearizable reads.
            assert proxy.succeed(application + query).strip() == "via-local-proxy"
            assert_denied(local + query + " --consistency=s", "etcdserver: user name is empty")
            assert_denied(retired + query + " --consistency=s", "etcdserver: permission denied")
            assert proxy.succeed(application + query + " --consistency=s").strip() == "via-local-proxy"

        with subtest("authorize reads of values returned by transactions"):
            proxy.succeed(application + "put /application/txn-cache from-transaction")
            # Range responses inside a transaction can populate the same cache.
            output = proxy.succeed("printf '\\nget /application/txn-cache\\n\\n\\n' | " + application + "txn")
            assert "SUCCESS" in output and "from-transaction" in output, output
            query = "get /application/txn-cache --consistency=s --print-value-only"
            assert_denied(local + query, "etcdserver: user name is empty")
            assert_denied(retired + query, "etcdserver: permission denied")
            assert proxy.succeed(application + query).strip() == "from-transaction"

        with subtest("honor permission revocation performed directly on the cluster"):
            query = "get /application/proxy --consistency=s --print-value-only"
            assert proxy.succeed(application + query).strip() == "via-local-proxy"
            # This mutation bypasses the proxy and its local cache invalidation.
            alpha.succeed(admin + "role revoke-permission application /application/ --prefix")
            for name in ["alpha", "beta", "gamma"]:
                direct = (
                    f"ETCDCTL_ENDPOINTS=https://etcd-{name}.example.test:2379 "
                    "etcdctl --user=application:public-test-application "
                )
                # Wait for every possible upstream to apply the revocation.
                # etcdctl is expected to fail; match its error under pipefail.
                alpha.wait_until_succeeds(
                    "(" + direct + query + ' 2>&1 || true) | grep -F "Error: etcdserver: permission denied"',
                    timeout=30,
                )
            assert_denied(application + query, "etcdserver: permission denied")
            alpha.succeed(admin + "role grant-permission application readwrite /application/ --prefix")
            proxy.wait_until_succeeds(application + "get /application/proxy")

        with subtest("keep authenticated leases alive beyond their original TTL"):
            granted = json.loads(proxy.succeed(application + "lease grant 15 --write-out=json"))
            lease = format(granted["ID"], "x")
            lease_ttl = granted["TTL"]
            lease_env = "env ETCDCTL_DIAL_TIMEOUT=30s "
            proxy.succeed(application + f"put /application/lease alive --lease={lease}")
            proxy.succeed(
                "systemd-run --unit=etcd-lease-keepalive --property=Type=exec "
                "--setenv=PATH=/run/current-system/sw/bin "
                "--property=StandardOutput=append:/tmp/etcd-lease-keepalive.json "
                + lease_env + application + f"lease keep-alive {lease} --write-out=json"
            )
            proxy.wait_for_unit("etcd-lease-keepalive.service")
            proxy.wait_until_succeeds("test -s /tmp/etcd-lease-keepalive.json", timeout=30)
            # Positive keepalive replies alone can conceal failed renewal.
            deadline = time.monotonic() + 2 * lease_ttl
            while time.monotonic() < deadline:
                proxy.succeed("systemctl is-active --quiet etcd-lease-keepalive.service")
                assert alpha.succeed(admin + "get /application/lease --print-value-only").strip() == "alive"
                time.sleep(2)

        with subtest("reject unauthorized renewal while the owner's keepalive stream is active"):
            # etcdctl 3.6.11 ignores command-timeout for keepalive; bound these probes externally.
            assert_denied(
                "timeout 30s " + lease_env + local + f"lease keep-alive {lease} --once",
                "etcdserver: user name is empty",
            )
            assert_denied(
                "timeout 30s " + lease_env + retired + f"lease keep-alive {lease} --once",
                "etcdserver: permission denied",
            )

        with subtest("expire the lease and its key after the keepalive client stops"):
            proxy.succeed(
                "systemctl is-active --quiet etcd-lease-keepalive.service",
                "systemctl stop etcd-lease-keepalive.service",
            )
            alpha.wait_until_succeeds(
                admin + f"lease timetolive {lease} --write-out=json | jq -e '.ttl == -1'",
                timeout=3 * lease_ttl,
            )
            alpha.wait_until_succeeds(
                admin + "get /application/lease --write-out=json | jq -e '(.count // 0) == 0'",
                timeout=lease_ttl,
            )

        def put_watch_value(client, key, value):
            # Connecting includes authentication, which can wait for a log write.
            result = json.loads(proxy.succeed("ETCDCTL_DIAL_TIMEOUT=5s " + client + f"put {key} {value} --write-out=json"))
            return result["header"]["revision"]

        def assert_watch_event(name, key, value, revision):
            proxy.wait_until_succeeds(
                "jq -e -s 'any(.[].Events[]?; "
                + f'(.kv.key | @base64d) == "{key}" and '
                + f'(.kv.value | @base64d) == "{value}" and .kv.mod_revision == {revision})'
                + f"' /tmp/etcd-watch-{name}.json",
                timeout=30,
            )

        def start_watch(client, name, key, options=""):
            revision = put_watch_value(client, key, "seed")
            proxy.succeed(
                f"systemd-run --unit=etcd-watch-{name} --property=Type=exec {options} "
                "--setenv=PATH=/run/current-system/sw/bin "
                f"--property=StandardOutput=append:/tmp/etcd-watch-{name}.json "
                "env ETCDCTL_DIAL_TIMEOUT=30s "
                + client + f"watch {key} --rev={revision} --write-out=json"
            )
            proxy.wait_for_unit(f"etcd-watch-{name}.service")
            # Receiving the seed at its known revision proves the watch is ready.
            assert_watch_event(name, key, "seed", revision)

        with subtest("deliver watch events to users with separate permissions"):
            start_watch(application, "application", "/application/watch")
            start_watch(retired, "retired", "/retired/watch")
            for client, name in [(application, "application"), (retired, "retired")]:
                key = f"/{name}/watch"
                revision = put_watch_value(client, key, "updated")
                assert_watch_event(name, key, "updated", revision)

        with subtest("start a new watch after the first watch's authentication token expires"):
            # Simple tokens expire after 15 seconds idle, checked every second.
            time.sleep(17)
            start_watch(application, "refreshed", "/application/watch-after-expiry")
            for client, name, key in [
                (application, "application", "/application/watch"),
                (retired, "retired", "/retired/watch"),
                (application, "refreshed", "/application/watch-after-expiry"),
            ]:
                revision = put_watch_value(client, key, "after-expiry")
                assert_watch_event(name, key, "after-expiry", revision)
                proxy.succeed(f"systemctl stop etcd-watch-{name}.service")

        with subtest("notify idle watchers of progress within 30 seconds"):
            proxy.succeed(
                "systemd-run --unit=etcd-watch-progress --property=Type=exec "
                "--setenv=PATH=/run/current-system/sw/bin "
                "--property=StandardOutput=append:/tmp/etcd-watch-progress.log "
                "env ETCDCTL_DIAL_TIMEOUT=30s "
                + application + "watch /application/progress --progress-notify"
            )
            proxy.wait_for_unit("etcd-watch-progress.service")
            proxy.wait_until_succeeds("grep -qF 'progress notify:' /tmp/etcd-watch-progress.log", timeout=30)
            proxy.succeed("systemctl stop etcd-watch-progress.service")

        # Each has a token and a stream of its own, to one of the members. The
        # other members forget the token after 15 seconds.
        shared = [f"shared-{n}" for n in range(9)]
        for n, name in enumerate(shared):
            start_watch(application, name, f"/application/{name}")
            # The proxy takes the members in turn. Steps of one length could
            # always bring the watch to the same one, so use two lengths.
            if n < 5:
                proxy.succeed(application + "get /application/proxy")
        time.sleep(17)

        with subtest("give up an upstream member that loses its power"):
            # The proxy has a connection to each member and takes them in turn.
            proxy.succeed(*[application + "get /application/proxy" for _ in range(6)])
            alpha.crash()
            proxy.wait_until_succeeds(application + "put /application/proxy after-member-loss", timeout=30)
            time.sleep(15)
            for _ in range(6):
                assert proxy.succeed(
                    "timeout 10 " + application + "get /application/proxy --print-value-only"
                ).strip() == "after-member-loss"

        with subtest("end the watches that the lost member served, and serve new ones of the same keys"):
            ended = []
            for name in shared:
                revision = put_watch_value(application, f"/application/{name}", "after-member-loss")
                if proxy.execute(f"systemctl is-active --quiet etcd-watch-{name}.service")[0] == 0:
                    assert_watch_event(name, f"/application/{name}", "after-member-loss", revision)
                else:
                    ended.append(name)
                # A member can also refuse a token that it has not received yet.
                start_watch(application, f"{name}-again", f"/application/{name}", "--property=Restart=on-failure --property=RestartSec=1")
            assert ended, "the lost member served none of the watches"

        with subtest("keep the local endpoint from unprivileged processes while the proxy is stopped"):
            proxy.succeed("systemctl stop idr-etcd-proxy-application.service")
            # A process holding the port would receive the clients' credentials.
            status, output = proxy.execute(
                "timeout 10 setpriv --reuid=65534 --regid=65534 --clear-groups "
                f"systemd-socket-activate --listen='[{address}]:1023' true 2>&1"
            )
            assert status != 0 and "Permission denied" in output, output
            proxy.succeed("systemctl start idr-etcd-proxy-application.service")
            proxy.wait_until_succeeds(application + "get /application/proxy")
      '';
    };
  };
}
