top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.clamav = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      linux = pkgs.pkgsLinux;
      socketGroup = "scan-clients";
      hex = text:
        lib.toLower (lib.concatMapStrings
          (character: lib.toHexString (lib.strings.charToInt character))
          (lib.stringToCharacters text));
      # What each signature finds. The worms' signatures are in versions of the
      # test database that upstream publishes for its tests of FreshClam.
      contents = {
        amber = {
          signature = "Idr.Test.amber.UNOFFICIAL";
          hex = hex "harmless-amber";
        };
        basalt = {
          signature = "Idr.Test.basalt.UNOFFICIAL";
          hex = hex "harmless-basalt";
        };
        cobalt = {
          signature = "Idr.Test.cobalt.UNOFFICIAL";
          hex = hex "harmless-cobalt";
        };
        # From version 5 on.
        sobig = {
          signature = "Win.Worm.Sobig-1";
          hex = "6fec40cb4ad432859b126508015369262a47554a451edfaae437057ac6d6683e4a187189b7daf883e3768a107b1f263cbf2dfaeef372e9258f2ded8943fe63fd5dbd6a317ce6f8953634874247aab83228a5caf585c1d3823cc123678823552d71af200b";
        };
        # From version 6 on.
        klez = {
          signature = "Win.Worm.Klez-1";
          hex = "2d4000bd08104000e89eeaffff80bd08104000be7d2d4000e849eaffff6a00e83500000064756d6d792e65786500653a5c77696e646f77735c53795374656d33325c644c6c63616368655c6464642e65786500ff254c404000ff25544040";
        };
        nothing = {
          signature = null;
          hex = hex "nothing";
        };
      };
      local = name: linux.writeText "${name}.ndb" "Idr.Test.${name}:0:*:${contents.${name}.hex}\n";
      # Verified with the release key that ClamAV embeds. The detached .sign
      # files beside them have a test certificate that expires in 2027.
      release = version:
        linux.runCommand "clamav-test-database-${version}" {} ''
          mkdir $out
          tar --extract --file=${linux.clamav.src} --to-stdout --wildcards \
            '*/freshclam_testfiles/test-${version}.cvd' > $out/test.cvd
        '';
      scanner = {
        imports = [top.self.modules.service.clamav];
        idr.clamav.feed.databases = {
          "test.ndb" = local "amber";
          "withdrawn.ndb" = local "basalt";
        };
      };
      testFeed = {
        ExtraDatabase = "test";
        ExcludeDatabase = ["main" "daily" "bytecode"];
      };
      mirror = nodes.beta.system.services.mirror.idr;
      replica = nodes.alpha.system.services.scanner.idr;
      # Named as a role names its services, with its ID: with the module's
      # prefix, longer than a user's name may be.
      localScanner = "local-scanner-0a1b2c3d4e5f";
      offMesh = nodes.beta.system.services.${localScanner}.idr.clamav;
      endpoint = nodes.alpha.system.services.mail.idr.clamav-client.mail;
      # Prints the names of the contents that are found, each by its own
      # signature. Only a failed connection prints "unreachable". Any other
      # reply or failure exits with an error, so that a broken probe never looks
      # like a denied one.
      probe = linux.writeText "clamav-probe.py" ''
        import json
        import socket
        import struct
        import sys

        target = sys.argv[1]
        local = target.startswith("/")
        found = []
        for name, content in json.loads('${builtins.toJSON contents}').items():
            connection = socket.socket(socket.AF_UNIX if local else socket.AF_INET6, socket.SOCK_STREAM)
            connection.settimeout(5)
            try:
                connection.connect(target if local else (target, ${toString endpoint.port}))
            except OSError:
                print("unreachable")
                sys.exit()
            data = b"An ordinary message with " + bytes.fromhex(content["hex"]) + b" inside."
            connection.sendall(b"zINSTREAM" + bytes(1) + struct.pack("!I", len(data)) + data + bytes(4))
            reply = connection.makefile("rb").read().rstrip(bytes(1)).decode()
            if reply == f"stream: {content['signature']} FOUND":
                found.append(name)
            elif reply != "stream: OK":
                sys.exit(f"{name}: {reply}")
        print(*found)
      '';
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "clamav";

      defaults.system.services.scanner = {
        imports = [scanner mirror.clamav-mirror.clients.scanner.module];
        idr.mesh = {
          id = "ac0000000011";
          rolling.enable = true;
        };
        idr.dataDirs.default.path = "/srv/scanner";
        idr.clamav = {
          clients.mail = {
            meshId = "ac0000000012";
            psk.exec = "printf %s ${lib.escapeShellArg meshFixture.psk}";
          };
          feed = {
            seed = release "1";
            settings = testFeed;
          };
        };
      };

      nodes.alpha = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        system.services.mail = {
          imports = [nodes.alpha.system.services.scanner.idr.clamav.clients.mail.module];
          idr.mesh.id = "ac0000000012";
          process.argv = ["${linux.coreutils}/bin/sleep" "infinity"];
          systemd.service.serviceConfig.DynamicUser = true;
        };
        specialisation.updated.configuration.system.services.scanner.idr.clamav.feed = {
          seed = lib.mkForce (release "5");
          databases = lib.mkForce {"test.ndb" = local "cobalt";};
        };
      };

      nodes.beta = {
        imports = [
          top.self.modules.nixos.private-groups
          (lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})
        ];
        idr.privateGroups = [
          {
            name = socketGroup;
            owner = "local scanner";
          }
        ];
        system.services.${localScanner} = {
          imports = [scanner];
          idr.dataDirs.default.path = "/srv/local-scanner";
          idr.clamav.settings.LocalSocketGroup = socketGroup;
        };
        systemd.tmpfiles.rules = [
          "d /srv/upstream 0755 root root -"
          "C /srv/upstream/test.cvd 0644 root root - ${release "1"}/test.cvd"
        ];
        system.services.upstream = {
          idr.network.join = "mirror";
          process.argv = [(lib.getExe linux.busybox) "httpd" "-f" "-p" "127.0.0.1:8081" "-h" "/srv/upstream"];
          systemd.service.serviceConfig.DynamicUser = true;
        };
        system.services.mirror = {
          imports = [top.self.modules.service.clamav-mirror];
          idr.mesh.id = "ac0000000013";
          idr.dataDirs.default.path = "/srv/cache";
          idr.clamav-mirror = {
            port = 8080;
            seed = release "1";
            clients.scanner = {
              meshId = "ac0000000011";
              psk.exec = "printf %s ${lib.escapeShellArg meshFixture.psk}";
            };
            settings =
              testFeed
              // {
                PrivateMirror = "http://127.0.0.1:8081";
                MaxAttempts = 1;
              };
          };
        };
      };

      testScript = ''
        from datetime import timedelta

        ${meshFixture.script}

        socket_path = "${replica.clamav.socket}"
        process = "systemctl show scanner.service -p MainPID -p InvocationID"
        update = "systemctl start scanner-freshclam.service"

        def probe(target):
            return f"${linux.python3}/bin/python3 ${probe} {target}"

        def scan(machine, target, service=None):
            command = probe(target)
            status, output = machine.execute(inside(command, service) if service else command)
            return output.strip() if status == 0 else f"probe exited with {status}: {output.strip()}"

        def addresses():
            status, output = alpha.execute(inside("getent ahostsv6 ${endpoint.host}", "mail"))
            return sorted({line.split()[0] for line in output.splitlines()}) if status == 0 else []

        def replicas(count):
            found = []

            def settled(_):
                found[:] = addresses()
                return len(found) == count

            retry(settled, timeout=timedelta(seconds=120))
            return found

        setup_mesh()
        alpha.wait_for_unit("mail.service")
        wait_registered(alpha, "mail")

        with subtest("every instance scans over its local socket"):
            for machine in [alpha, beta]:
                retry(lambda _: scan(machine, socket_path) == "amber basalt", timeout=timedelta(seconds=120))
            retry(lambda _: scan(beta, "${offMesh.socket}") == "amber basalt", timeout=timedelta(seconds=120))
            listeners = beta.succeed(inside("ss -Hltn 'sport = :${toString offMesh.port}'", "${localScanner}"))
            assert listeners.strip() == "", listeners
            user = beta.succeed("systemctl show -P User ${localScanner}.service").strip()
            assert user == "${offMesh.instance}" and user.startswith("clamav-local-scanner-0") and len(user) == 31, user

        with subtest("an unprivileged service needs the socket's group to scan"):
            unprivileged = "systemd-run --quiet --pipe --wait --collect -p DynamicUser=yes "
            local_scan = probe("${offMesh.socket}")
            reply = beta.succeed(unprivileged + "-p SupplementaryGroups=${socketGroup} " + local_scan).strip()
            assert reply == "amber basalt", reply
            refused = beta.succeed(unprivileged + local_scan).strip()
            assert refused == "unreachable", refused

        with subtest("each replica serves the granted client only"):
            for address in replicas(2):
                retry(lambda _: scan(alpha, address, "mail") == "amber basalt", timeout=timedelta(seconds=60))
                denied = scan(alpha, address, "app")
                assert denied == "unreachable", denied
                assert scan(alpha, address, "mail") == "amber basalt"

        with subtest("monitoring reports the scanner as up"):
            alpha.wait_until_succeeds("grep '^idr_clamav_up 1$' ${replica.telemetry.metrics.clamav.file}", timeout=90)

        with subtest("a deployment replaces the signatures in the running clamd"):
            before = alpha.succeed(process)
            alpha.succeed("/run/booted-system/specialisation/updated/bin/switch-to-configuration test", timeout=90)
            retry(lambda _: scan(alpha, socket_path) == "cobalt sobig", timeout=timedelta(seconds=90))
            assert alpha.succeed(process) == before

        mirror_url = "${replica.clamav.feed.settings.PrivateMirror}"
        fetch = "curl --noproxy '*' -sS --connect-timeout 2 --max-time 5 "
        published = inside(fetch + f"-f {mirror_url}/test.cvd", "scanner")
        cld = inside(fetch + f"-f {mirror_url}/test.cld", "scanner")
        mirror_db = "${mirror.stateDirectories.default}/db"
        mirror_metrics = "${mirror.telemetry.metrics.mirror.file}"
        refresh = "systemctl start mirror-freshclam.service"

        with subtest("the private mirror serves whole databases and header ranges to scanners"):
            beta.wait_for_unit("mirror.service")
            wait_registered(beta, "mirror")
            beta.wait_for_unit("upstream.service")
            beta.succeed("systemctl is-active mirror-freshclam.timer")
            scores = beta.succeed("systemd-analyze security --no-pager --threshold=15 mirror.service mirror-databases.service mirror-freshclam.service")
            print([line for line in scores.splitlines() if "exposure level" in line])
            seeded = published + " | cmp - ${release "1"}/test.cvd"
            alpha.wait_until_succeeds(seeded, timeout=30)
            status = fetch + "-o /dev/null -w '%{http_code} %{size_download}' "
            assert alpha.succeed(inside(status + f"-r 0-511 {mirror_url}/test.cvd", "scanner")).strip() == "206 512"
            alpha.fail(inside(fetch + f"-f {mirror_url}/test.cvd -o /dev/null", "app"))

        with subtest("FreshClam refuses a truncated update and the mirror keeps serving the seed"):
            beta.succeed("head -c -1 ${release "5"}/test.cvd > /srv/upstream/test.cvd")
            beta.fail(refresh)
            beta.succeed(f"grep -Fx 'idr_clamav_mirror_update_failed 1' {mirror_metrics}")
            alpha.succeed(seeded)
            for name in ["freshclam.dat", "freshclam-success", "databases.json"]:
                assert alpha.succeed(inside(status + f"{mirror_url}/{name}", "scanner")).split()[0] == "404"

        with subtest("FreshClam updates the signatures in the running clamd"):
            alpha.succeed("systemctl is-active scanner-freshclam.timer")
            beta.succeed("cp ${release "6"}/test.cvd /srv/upstream/test.cvd", refresh)
            beta.succeed(f"grep -Fx 'idr_clamav_mirror_update_failed 0' {mirror_metrics}",
                         f"""grep -Fx 'idr_clamav_mirror_database_version{{database="test"}} 6' {mirror_metrics}""")
            updated = published + " | cmp - ${release "6"}/test.cvd"
            alpha.succeed(updated)

            # As after an interrupted seed installation, the older CLD is still
            # published beside the newer CVD. Both formats use the same header.
            beta.succeed(f"cp ${release "5"}/test.cvd {mirror_db}/test.cld")
            alpha.succeed(cld + " | cmp - ${release "5"}/test.cvd")
            beta.succeed("systemctl restart mirror-databases.service")
            assert alpha.succeed(inside(status + f"{mirror_url}/test.cld", "scanner")).split()[0] == "404"
            # Only the mirror's persisted copy can supply version 6 after reboot.
            beta.succeed("rm /srv/upstream/test.cvd")
            for machine, found in [(alpha, "cobalt klez sobig"), (beta, "amber basalt klez sobig")]:
                running = machine.succeed(process)
                machine.succeed(update)
                retry(lambda _: scan(machine, socket_path) == found, timeout=timedelta(seconds=60))
                assert machine.succeed(process) == running
            alpha.succeed(update)

        with subtest("the replaced signatures survive a restart"):
            alpha.succeed("systemctl restart scanner.service")
            retry(lambda _: scan(alpha, socket_path) == "cobalt klez sobig", timeout=timedelta(seconds=60))
            assert alpha.succeed(process) != before

        with subtest("monitoring reports the updates"):
            for sample in ['runs_total{result="updated"} 1', 'runs_total{result="current"} [1-9]', "duration_seconds [0-9.]*[1-9]"]:
                alpha.wait_until_succeeds(f"grep '^idr_clamav_feed_{sample}' ${replica.telemetry.metrics.clamav.file}", timeout=60)

        with subtest("the service name keeps working when a replica is withdrawn"):
            replicas(2)
            beta.succeed("systemctl stop scanner.service")
            replicas(1)
            # Only alpha has the new signature, so this reply is from the remaining replica.
            retry(lambda _: scan(alpha, "${endpoint.host}", "mail") == "cobalt klez sobig", timeout=timedelta(seconds=30))

        with subtest("a rebooted replica scans and serves the client again"):
            beta.shutdown()
            beta.start()
            alpha.wait_until_succeeds(updated, timeout=120)
            # The older seed leaves the update in place.
            retry(lambda _: scan(beta, socket_path) == "amber basalt klez sobig", timeout=timedelta(seconds=120))
            retry(
                lambda _: {scan(alpha, address, "mail") for address in addresses()}
                == {"amber basalt klez sobig", "cobalt klez sobig"},
                timeout=timedelta(seconds=120),
            )

        with subtest("recovery keeps a newer CLD"):
            beta.succeed(f"mv {mirror_db}/test.cvd {mirror_db}/test.cld",
                         f"cp ${release "5"}/test.cvd {mirror_db}/test.cvd",
                         "systemctl restart mirror-databases.service")
            alpha.succeed(cld + " | cmp - ${release "6"}/test.cvd")
            assert alpha.succeed(inside(status + f"{mirror_url}/test.cvd", "scanner")).split()[0] == "404"
      '';
    });
  };
}
