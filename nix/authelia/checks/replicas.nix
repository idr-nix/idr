# Two instances of one Authelia service, on alpha and beta, that share a
# PostgreSQL database and Redis sessions, both mesh workloads that only the
# test provisions: a session works through either instance, and outlives
# either; outages of Redis and PostgreSQL open nothing, and recover.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.authelia-replicas = pkgs.testers.runNixOSTest ({
      autheliaFixture,
      meshFixture,
      ...
    }: let
      inherit (autheliaFixture) fixtures psk ingressId autheliaId;
      redisId = "dddddddddddd";
      postgresId = "eeeeeeeeeeee";
      # A peer of Authelia's that accepts it on a port.
      serving = port: {
        ${autheliaId} = {
          inherit psk;
          inbound = [
            {
              proto = "tcp";
              inherit port;
            }
          ];
        };
      };
      authelia = {
        imports = [top.self.modules.service.authelia autheliaFixture.examples.shared];
        idr.mesh = {
          id = autheliaId;
          peers = {
            ${redisId}.psk = psk;
            ${postgresId}.psk = psk;
          };
        };
        idr.envoy.gateways.public = {
          id = ingressId;
          inherit psk;
          ingress = {};
        };
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "authelia-replicas";

      nodes = {
        alpha = {nodes, ...}: {
          virtualisation.memorySize = lib.mkForce 1536;
          system.services.ingress = autheliaFixture.ingress [
            nodes.beta.system.services.auth.idr.envoy.gateways.public.module
            nodes.beta.system.services.whoami.idr.envoy.gateways.public.module
          ];
          system.services.auth = authelia;
          # Redis without persistence: its restart ends every session.
          system.services.redis = {
            imports = [top.self.modules.service.mesh];
            idr.mesh = {
              id = redisId;
              peers = serving 6379;
            };
            process.argv = [
              (lib.getExe' pkgs.redis "redis-server")
              "--port"
              "6379"
              "--bind"
              "::"
              "--protected-mode"
              "no"
              "--requirepass"
              "synthetic-redis-password"
              "--save"
              ""
              "--appendonly"
              "no"
            ];
            systemd.service.serviceConfig.DynamicUser = true;
          };
          system.services.postgres = {
            imports = [top.self.modules.service.mesh];
            idr.mesh = {
              id = postgresId;
              peers = serving 5432;
            };
            process.argv = [(lib.getExe' pkgs.postgresql "postgres") "-D" "/var/lib/test-postgres/data" "-c" "listen_addresses=*" "-c" "unix_socket_directories=/run/test-postgres"];
            systemd.service.serviceConfig = {
              DynamicUser = true;
              StateDirectory = "test-postgres";
              RuntimeDirectory = "test-postgres";
              ExecStartPre = pkgs.writeShellScript "test-postgres-init" ''
                set -eu
                data=/var/lib/test-postgres/data
                [ -e "$data/PG_VERSION" ] && exit 0
                ${pkgs.postgresql}/bin/initdb --pgdata="$data" --username=authelia --pwfile=${fixtures}/postgres-password --auth=scram-sha-256
                echo "host all all ::/0 scram-sha-256" >> "$data/pg_hba.conf"
                echo "CREATE DATABASE authelia;" | ${pkgs.postgresql}/bin/postgres --single -D "$data" postgres
              '';
            };
          };
        };
        beta = {
          system.services.auth = authelia;
          system.services.whoami = {
            imports = [autheliaFixture.whoami];
            idr.mesh.id = "555555555555";
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress = {};
            };
          };
        };
      };

      testScript =
        meshFixture.script
        + autheliaFixture.script
        + ''
          def healthy(count):
              alpha.wait_until_succeeds(
                  "test $(curl --silent --unix-socket /run/idr-envoy-ingress/admin http://admin/clusters"
                  + f" | grep -c '${autheliaId}-authelia::.*health_flags::healthy') = {count}",
                  timeout=120,
              )

          def authorized(jar, user):
              status, _, body = https("app.example.test", "/", jar)
              return status == 200 and f"Remote-User: {user}" in body

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          for service in ["postgres", "redis", "auth"]:
              alpha.wait_for_unit(f"{service}.service")
              wait_registered(alpha, service)
          beta.wait_for_unit("auth.service")
          wait_registered(beta, "auth")
          wait_registered(beta, "whoami")
          alpha.succeed("systemctl start ingress.service")
          alpha.wait_for_unit("ingress.service")
          wait_registered(alpha, "ingress")
          healthy(2)

          with subtest("a session works through either instance, and outlives the removal of either"):
              assert login("alice", "alice", "alice-password")[0] == 200
              assert https("app.example.test", "/", "alice")[0] == 200
              for stopped in [alpha, beta]:
                  stopped.succeed("systemctl stop auth.service")
                  healthy(1)
                  retry(lambda _: authorized("alice", "alice"), timeout_seconds=60)
                  for _ in range(4):
                      status, _, body = https("app.example.test", "/", "alice")
                      assert status == 200 and "Remote-User: alice" in body, (status, body)
                  stopped.succeed("systemctl start auth.service")
                  healthy(2)

          with subtest("while Redis is down, nothing opens, and new sessions work once it is back"):
              alpha.succeed("systemctl stop redis.service")
              assert https("app.example.test", "/", "alice")[0] != 200
              assert login("late", "bob", "bob-password")[0] != 200
              alpha.succeed("systemctl start redis.service")
              wait_registered(alpha, "redis")
              beta.wait_until_succeeds(
                  "curl --noproxy '*' --silent --max-time 10 --cacert ${fixtures}/ca.pem"
                  + " --resolve auth.example.test:443:[${autheliaFixture.hosts.alpha}] --cookie-jar /tmp/late"
                  + " --header 'Content-Type: application/json' --data '{\"username\": \"bob\", \"password\": \"bob-password\"}'"
                  + " https://auth.example.test/api/firstfactor | grep -q '\"status\":\"OK\"'",
                  timeout=60,
              )
              # Redis kept no sessions.
              assert https("app.example.test", "/", "alice", options="--header 'Accept: application/json'")[0] == 401
              # The authorizing replica can discover Redis after the login replica.
              retry(lambda _: authorized("late", "bob"), timeout_seconds=60)

          with subtest("while PostgreSQL is down, nobody new gets in, and logins work once it is back"):
              alpha.succeed("systemctl stop postgres.service")
              assert login("later", "alice", "alice-password")[0] != 200
              assert https("app.example.test", "/", "later", options="--header 'Accept: application/json'")[0] == 401
              alpha.succeed("systemctl start postgres.service")
              wait_registered(alpha, "postgres")
              beta.wait_until_succeeds(
                  "curl --noproxy '*' --silent --max-time 10 --cacert ${fixtures}/ca.pem"
                  + " --resolve auth.example.test:443:[${autheliaFixture.hosts.alpha}] --cookie-jar /tmp/later"
                  + " --header 'Content-Type: application/json' --data '{\"username\": \"alice\", \"password\": \"alice-password\"}'"
                  + " https://auth.example.test/api/firstfactor | grep -q '\"status\":\"OK\"'",
                  timeout=60,
              )
              retry(lambda _: authorized("later", "alice"), timeout_seconds=60)
        '';
    });
  };
}
