# The gateways' realm, zone group and zone as declared: the gateway's own
# `default` ones take the declared names, a placement target has pools of its
# own, the gateway serves the zone, and a change to the declaration is one
# more period. A bucket with versions and a policy, which leaves it. And an
# account of the gateway, with its root, a user whose
# managed policy says what it may do, and a role.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    gateway = "b2b2b2b2b2b2";
    consumer = "f6f6f6f6f6f6";
    accessKey = "AKIAIDRCEPHTEST00001";
    target = name: {
      inherit name;
      tags = [];
      storage_classes = ["STANDARD"];
    };
    pools = name: {
      key = name;
      val = {
        index_pool = "main-a.rgw.${name}.index";
        data_extra_pool = "main-a.rgw.${name}.non-ec";
        storage_classes.STANDARD.data_pool = "main-a.rgw.${name}.data";
      };
    };
    site = targets: iam:
      common.gatewayCluster {
        idr.ceph = {
          clients.rgw-a = {
            entity = "client.rgw.a";
            meshId = gateway;
            psk = common.key "client-psk";
            key = common.key "rgw-a";
            caps = {
              mon = "allow rw";
              osd = "allow rwx";
            };
          };
          cluster.rgw =
            lib.recursiveUpdate {
              realm = "storage";
              zonegroup = {
                name = "main";
                settings.placement_targets = map target targets;
              };
              zone = {
                name = "main-a";
                settings.placement_pools = map pools targets;
              };
              endpoint = "http://${gateway}.mesh";
              users.reports = {
                display_name = "Reports";
                keys.${accessKey} = common.key "s3-secret";
              };
            }
            iam;
        };
      };
    account = "RGW11111111111111111";
    readOnly = "arn:aws:iam::aws:policy/AmazonS3ReadOnlyAccess";
    # An account with its root, a user that may read, and a role.
    team = policies: public: {
      # A bucket that keeps versions, which anyone may read while its policy
      # says so.
      buckets.published = {
        owner = "reports";
        versioning = true;
        policy =
          if public
          then {
            Version = "2012-10-17";
            Statement = [
              {
                Effect = "Allow";
                Principal = "*";
                Action = ["s3:GetObject"];
                Resource = ["arn:aws:s3:::published/*"];
              }
            ];
          }
          else null;
      };
      accounts.team = {
        id = account;
        limits.max_users = 10;
      };
      users.owner = {
        display_name = "Owner";
        account = "team";
        account_root = true;
        keys.AKIAIDRCEPHTEST00002 = common.key "s3-secret";
      };
      users.worker = {
        display_name = "Worker";
        account = "team";
        managed_policies = policies;
        keys.AKIAIDRCEPHTEST00003 = common.key "s3-secret";
      };
    };
    # A role that the worker may take.
    role = {
      account = "team";
      assume_role_policy = {
        Version = "2012-10-17";
        Statement = [
          {
            Effect = "Allow";
            Principal.AWS = ["arn:aws:iam::${account}:user/worker"];
            Action = ["sts:AssumeRole"];
          }
        ];
      };
      max_session_duration = 7200;
      policies.objects = {
        Version = "2012-10-17";
        Statement = [
          {
            Effect = "Allow";
            Action = ["s3:GetObject"];
            Resource = ["arn:aws:s3:::*"];
          }
        ];
      };
    };
    check = name: declaration: extended: script:
      pkgs.testers.runNixOSTest {
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        inherit name;

        nodes = lib.mkMerge [
          (lib.mapAttrs (name: local: {
              imports = [(common.machine name)];
              system.services.ceph = common.service declaration local;
              specialisation.extended.configuration.system.services.ceph = lib.mkForce (common.service extended local);
            })
            common.daemons)
          {
            gamma = {config, ...}: {
              system.services.s3 = {
                imports = [top.self.modules.service.mesh top.self.modules.service.ceph-rgw config.system.services.ceph.idr.ceph.clients.rgw-a.module common.manual];
                idr.mesh.id = gateway;
                idr.mesh.peers.${consumer} = {
                  psk = common.key "client-psk";
                  inbound = [
                    {
                      proto = "tcp";
                      port = 80;
                    }
                  ];
                };
                idr.ceph-rgw.client = "rgw-a";
              };
            };
            # A service that uses S3.
            alpha = {pkgs, ...}: {
              environment.systemPackages = [
                (pkgs.writeShellScriptBin "s3" ''
                  secret=$(cat /run/secrets/s3-secret)
                  exec nsenter --target "$(systemctl show shopper.service --property=MainPID --value)" --mount --net -- \
                    curl --noproxy '*' --silent --show-error --fail-with-body --max-time 20 \
                      --aws-sigv4 aws:amz:default:s3 --user "''${S3_ACCESS:-${accessKey}}:$secret" "''${@:2}" "http://${gateway}.mesh$1"
                '')
              ];
              idr.secrets-source.s3-secret = common.key "s3-secret";
              system.services.shopper = {
                imports = [top.self.modules.service.mesh common.manual];
                idr.mesh.id = consumer;
                idr.mesh.peers.${gateway}.psk = common.key "client-psk";
                process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
                systemd.service.serviceConfig.DynamicUser = true;
              };
            };
          }
        ];

        testScript =
          common.script
          + ''
            machines = [alpha, beta, gamma]
            gateway = "idr-ceph ceph radosgw-admin "
            form_cluster((gamma, "s3"), (alpha, "shopper"))
          ''
          + script;
      };
  in {
    checks.ceph-realm = check "ceph-realm" (site ["cold"] {}) (site ["cold" "archive"] {users.reports.display_name = "Daily reports";}) ''
      def settled():
          # The declaration is applied, and nothing is left to change.
          retry(lambda _: any(machine.execute("jq -e '.state.ok and .state.changed == 0' /run/idr-ceph-ceph-apply/status.json")[0] == 0 for machine in machines), timeout_seconds=180)

      with subtest("the realm, zone group and zone are as declared"):
          alpha.wait_until_succeeds(gateway + "period get | jq -e '[.period_map.zonegroups[].name] == [\"main\"]'", timeout=240)
          alpha.succeed(gateway + "realm list | jq -e '.realms == [\"storage\"]'")
          # The gateway's own zone group and zone took the declared names.
          alpha.succeed(gateway + "zonegroup list | jq -e '.zonegroups == [\"main\"]'")
          alpha.succeed(gateway + "zone list | jq -e '.zones == [\"main-a\"]'")
          alpha.succeed(gateway + "zonegroup get --rgw-zonegroup main | jq -e '.is_master and ([.placement_targets[].name] | index(\"cold\") != null)'")
          alpha.succeed(gateway + "zone get --rgw-zone main-a | jq -e '[.placement_pools[].key] | index(\"cold\") != null'")

      with subtest("the gateway serves the declared zone"):
          started(gamma, "s3", 180)
          started(alpha, "shopper", 120)
          alpha.wait_until_succeeds("s3 /orders -X PUT", timeout=180)
          alpha.succeed("s3 /orders/first -T /etc/hostname")
          alpha.succeed("s3 /orders/first | grep alpha")
          alpha.succeed(gateway + "bucket stats --bucket orders | jq -e '.owner == \"reports\"'")

      with subtest("the realm's period is taken once"):
          # A pass that changes nothing has taken no period of its own.
          settled()
          epoch = int(alpha.succeed(gateway + "period get | jq .epoch"))

      with subtest("a change to the declaration is one more period"):
          switch("extended")
          alpha.wait_until_succeeds(gateway + "period get | jq -e '[.period_map.zonegroups[0].placement_targets[].name] | index(\"archive\") != null'", timeout=180)
          settled()
          assert int(alpha.succeed(gateway + "period get | jq .epoch")) == epoch + 1
          alpha.wait_until_succeeds(gateway + """user info --uid reports | jq -e '.display_name == "Daily reports"'""", timeout=120)
          # The first target is as it was, and the gateway serves on.
          alpha.succeed(gateway + "zone get --rgw-zone main-a | jq -e '[.placement_pools[].key] | (index(\"cold\") != null and index(\"archive\") != null)'")
          alpha.succeed("s3 /orders/first | grep alpha")
    '';

    checks.ceph-gateway-iam =
      check "ceph-gateway-iam"
      (site ["cold"] (team [readOnly] true // {roles.reader = role;}))
      (site ["cold"] (team ["arn:aws:iam::aws:policy/AmazonS3FullAccess"] false // {roles.auditor = role;}))
      ''
        # S3 without a key, from the service.
        anonymous = "nsenter --target \"$(systemctl show shopper.service --property=MainPID --value)\" --mount --net -- curl --noproxy '*' --silent --show-error --max-time 20 http://${gateway}.mesh/published/first"

        with subtest("a bucket keeps versions, and anyone reads it by its policy"):
            alpha.wait_until_succeeds(gateway + "bucket stats --bucket published | jq -e '.versioning == \"enabled\" and .owner == \"reports\"'", timeout=180)
            started(gamma, "s3", 180)
            started(alpha, "shopper", 120)
            alpha.wait_until_succeeds("s3 /published/first -T /etc/hostname", timeout=120)
            alpha.wait_until_succeeds(anonymous + " --fail | grep alpha", timeout=60)

        with subtest("an account has its users, their policies and a role"):
            alpha.wait_until_succeeds(gateway + "account get --account-id ${account} | jq -e '.name == \"team\" and .max_users == 10'", timeout=180)
            alpha.wait_until_succeeds(gateway + "user info --uid owner | jq -e '.account_id == \"${account}\" and .type == \"root\"'", timeout=120)
            alpha.wait_until_succeeds(gateway + "user policy list attached --uid worker | grep -F ${readOnly}", timeout=120)
            alpha.wait_until_succeeds(gateway + "role get --role-name reader --account-id ${account} | jq -e '.MaxSessionDuration == 7200 and (.PermissionPolicies | map(.PolicyName) == [\"objects\"])'", timeout=120)
            # The account's root makes a bucket, which the user may read
            # and not write.
            alpha.wait_until_succeeds("S3_ACCESS=AKIAIDRCEPHTEST00002 s3 /ledger -X PUT", timeout=120)
            alpha.succeed("S3_ACCESS=AKIAIDRCEPHTEST00002 s3 /ledger/first -T /etc/hostname")
            alpha.wait_until_succeeds("S3_ACCESS=AKIAIDRCEPHTEST00003 s3 /ledger/first | grep alpha", timeout=60)
            alpha.succeed("S3_ACCESS=AKIAIDRCEPHTEST00003 s3 /ledger/second -T /etc/hostname --no-fail-with-body -o /dev/null -w '%{http_code}' | grep -x 403")

        with subtest("the bucket, user and roles take their new policies"):
            epoch = int(alpha.succeed(gateway + "period get | jq .epoch"))
            switch("extended")
            # The bucket has no policy now.
            alpha.wait_until_succeeds(anonymous + " -o /dev/null -w '%{http_code}' | grep -x 403", timeout=120)
            # The user has its new policy alone, and the role that left the
            # declaration is gone.
            alpha.wait_until_succeeds("S3_ACCESS=AKIAIDRCEPHTEST00003 s3 /ledger/second -T /etc/hostname", timeout=120)
            alpha.wait_until_succeeds(gateway + """user policy list attached --uid worker | jq -e '(if type == "array" then . else .AttachedPolicies end) == ["arn:aws:iam::aws:policy/AmazonS3FullAccess"]'""", timeout=120)
            alpha.wait_until_succeeds(gateway + """role list --account-id ${account} | jq -e '[.[].RoleName] == ["auditor"]'""", timeout=120)
            assert int(alpha.succeed(gateway + "period get | jq .epoch")) == epoch
      '';
  };
}
