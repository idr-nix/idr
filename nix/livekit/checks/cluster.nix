# A room on alpha. Its participants join through different signalling
# servers on the mesh. Redis can move or become unreachable while the
# server carrying the media keeps its participants.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.livekit-cluster = pkgs.testers.runNixOSTest ({
      valkeyFixture,
      nodes,
      ...
    }: let
      inherit (valkeyFixture) psk value;
      lk = lib.getExe pkgs.pkgsLinux.livekit-cli;
      tone = import ./tone.nix pkgs.pkgsLinux;
      dbId = "777777777777";
      mediaId = "888888888888";
      clientId = "999999999999";
      apiSecret = "public-livekit-cluster-api-secret";
      store = name: {
        imports = [top.self.modules.service.valkey];
        idr.mesh.id = dbId;
        idr.mesh.peers.${dbId}.psk = psk;
        idr.dataDirs.default.path = "/srv/events";
        idr.valkey = {
          clients.media = {
            meshId = mediaId;
            inherit psk;
            passwords = [(value "public-media-password")];
          };
          memberPasswords = [(value "public-members-password")];
          sentinel = {
            enable = true;
            arbiter = name == "gamma";
            monitor = {
              down-after-milliseconds = 5000;
              failover-timeout = 10000;
            };
          };
        };
      };
      media = {config, ...}: let
        db = config.idr.valkey-client.media;
      in {
        imports = [
          top.self.modules.service.livekit
          nodes.alpha.system.services.events.idr.valkey.clients.media.module
        ];
        idr.mesh.id = mediaId;
        idr.secrets.operator = value apiSecret;
        idr.mesh.peers.${clientId} = {
          inherit psk;
          inbound = {
            api = {
              proto = "tcp";
              port = 7880;
            };
            audio = {
              proto = "udp";
              port = 7882;
            };
          };
        };
        idr.livekit = {
          replicas = {
            enable = true;
            inherit psk;
          };
          settings = {
            redis = {
              sentinel_master_name = db.sentinel.primaryName;
              sentinel_addresses = ["${db.host}:${toString db.sentinel.port}"];
              username = db.user;
              password = db.password;
            };
            keys.operator = config.idr.secrets.operator;
            prometheus.port = 6789;
          };
        };
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
    in {
      imports = [(lib.modules.importApply ../../valkey/checks/fixture.nix {inherit top;})];
      name = "livekit-cluster";
      nodes = lib.mkMerge [
        (lib.genAttrs ["alpha" "beta" "gamma"] (name: {
          system.services.events = store name;
        }))
        (lib.genAttrs ["alpha" "beta"] (_: {system.services.media = media;}))
        {
          gamma = {
            imports = [valkeyFixture.gamma];
            system.services.audience.imports = [
              nodes.alpha.system.services.media.idr.mesh.peers.${clientId}.module
              valkeyFixture.application
            ];
          };
        }
      ];

      testScript = ''
        from datetime import timedelta
        ${valkeyFixture.script}
        media_ns = "nsenter --net=/run/idr-mesh-netns/media/namespace "
        audience = "/run/idr-mesh-netns/audience/namespace"

        def ready(machine):
            machine.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/media/status.json", timeout=90)

        def start_server(machine):
            machine.succeed("systemctl start media.service")
            ready(machine)
            device = json.loads(machine.succeed("ip -n idr-mesh-media -j -6 addr show dev idr-mesh scope global"))[0]
            address = next(item["local"] for item in device["addr_info"] if item["prefixlen"] == 128)
            return f"${lk} --url ws://[{address}]:7880 --api-key operator --api-secret ${apiSecret} "

        def room(server, command):
            return f"nsenter --net={audience} {server}room {command}"

        def join(server, identity, options):
            gamma.succeed(
                f"systemd-run --unit={identity} --property=NetworkNamespacePath={audience} --setenv=HOME=/tmp "
                + f"{server}room join --identity {identity} {options} studio"
            )

        def owner(machine, name):
            assigned = admin(machine, f"HGET room_node_map {name}", "events")
            assert assigned, name
            return assigned

        def flowing():
            def packets():
                return int(alpha.succeed(
                    media_ns + "curl -gfsS 'http://[::1]:6789/metrics'"
                    + """ | awk '/^livekit_packet_total[{]/ && /direction="outgoing"/ {n += $NF} END {print n + 0}'"""
                ))
            before = packets()
            retry(lambda _: packets() >= before + 50, timeout=timedelta(seconds=20))

        primary = "idr-valkey-cli events --raw INFO replication | grep -q role:master"
        participants = "participants list studio | grep -F 'speaker (ACTIVE)'"
        with subtest("a room on alpha has participants signalling through both replicas"):
            alpha.start()
            alpha.wait_until_succeeds("journalctl -u events --grep 'Waiting for the Sentinels to agree'", timeout=120)
            beta.start()
            gamma.start()
            for machine in (alpha, beta, gamma):
                machine.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/events/status.json", timeout=120)
            alpha.wait_until_succeeds(primary)
            alpha.wait_until_succeeds("idr-valkey-cli events --raw INFO replication | grep -q connected_slaves:1")
            gamma.wait_for_unit("audience.service")
            first = start_server(alpha)
            gamma.wait_until_succeeds(room(first, "create studio"), timeout=30)
            studio = owner(alpha, "studio")
            second = start_server(beta)
            gamma.wait_until_succeeds(room(second, "list studio | grep -w studio"), timeout=30)
            join(first, "speaker", "--publish ${tone}")
            gamma.wait_until_succeeds(room(second, participants), timeout=30)
            join(second, "listener", "--auto-subscribe")
            gamma.wait_until_succeeds("journalctl -u listener --grep 'track subscribed'", timeout=30)
            flowing()

        with subtest("both servers follow the Sentinel promotion and keep the room"):
            admin(alpha, "SENTINEL FAILOVER valkey COORDINATED", "events", sentinel=True)
            beta.wait_until_succeeds(primary, timeout=60)
            alpha.wait_until_succeeds("idr-valkey-cli events --raw INFO replication | grep -q role:slave")
            assert owner(beta, "studio") == studio
            for server in (first, second):
                gamma.wait_until_succeeds(room(server, participants), timeout=45)
            flowing()

        with subtest("while alpha loses Redis, its media flows and beta takes new rooms"):
            alpha.succeed(
                media_ns + "nft add table inet outage",
                media_ns + "nft 'add chain inet outage output { type filter hook output priority -50; }'",
                media_ns + "nft 'add rule inet outage output tcp dport { 6379, 26379 } reject with tcp reset'",
            )
            alpha.wait_until_succeeds("jq -e '.ready == false' /run/idr-mesh-readiness/media/status.json", timeout=45)
            flowing()
            gamma.succeed(room(second, "create other"))
            other = owner(beta, "other")
            assert other != studio
            alpha.succeed(media_ns + "nft delete table inet outage")
            ready(alpha)
            assert owner(beta, "studio") == studio
            gamma.wait_until_succeeds(room(first, participants), timeout=30)

        with subtest("a rolling restart waits for the call while new rooms go to beta"):
            invocation = "systemctl show media.service -P InvocationID"
            previous = alpha.succeed(invocation).strip()
            alpha.succeed("systemctl --no-block restart media.service")
            alpha.wait_until_succeeds("journalctl -u media --grep 'waiting for participants to exit'", timeout=60)
            gamma.succeed(room(second, "create handover"))
            assert owner(beta, "handover") == other
            flowing()
            assert alpha.succeed(invocation).strip() == previous
            gamma.succeed("systemctl stop speaker listener")
            alpha.wait_until_succeeds(f"systemctl is-active media && test $({invocation}) != {previous}", timeout=60)
            ready(alpha)

        with subtest("losing beta takes out a media server and the primary together"):
            beta.wait_until_succeeds("idr-valkey-cli events --raw INFO replication | grep -q connected_slaves:1")
            crash(beta, "events", "media")
            alpha.wait_until_succeeds(primary, timeout=90)
            gamma.wait_until_succeeds(room(first, "create recovered"), timeout=90)
            ready(alpha)
            assert owner(alpha, "recovered") != other
      '';
    });
  };
}
