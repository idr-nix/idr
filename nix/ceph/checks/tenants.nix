# Placement and tenants: a CRUSH rule, an erasure-coded pool and a quota are
# as declared; two services each use a CephFS subvolume of their own, and
# neither reaches the other's; a tenant's key is replaced under its mount.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    tenant = name: meshId: {
      inherit meshId;
      psk = common.key "client-psk";
      key = common.key "tenant-${name}";
      caps = {
        mon = "allow r";
        mds = "allow rw fsname=shared path=/volumes/tenants/${name}";
        osd = "allow rw pool=fs_data namespace=fsvolumens__tenants_${name}";
      };
    };
    tenants = {
      one = "1a1a1a1a1a1a";
      two = "2b2b2b2b2b2b";
    };
    machines = {
      one = "alpha";
      two = "beta";
    };
    changes = {
      idr.ceph = {
        clients = lib.mapAttrs tenant tenants;
        cluster = {
          crush.rules.by-osd.failure_domain = "osd";
          erasure_code_profiles.ec21 = {
            k = 2;
            m = 1;
            crush-failure-domain = "osd";
          };
          pools = {
            coded = {
              type = "erasure";
              erasure_code_profile = "ec21";
              application.rados = {};
              properties = {
                pg_num = 8;
                pg_autoscale_mode = "off";
              };
            };
            limited = {
              application.rados = {};
              properties = common.smallPool // {crush_rule = "by-osd";};
              quota.max_objects = 2;
            };
          };
          fs.shared.subvolume_groups.tenants.subvolumes = {
            one = {
              size = "64M";
              namespace_isolated = true;
            };
            two.namespace_isolated = true;
          };
        };
      };
    };
    declaration = common.cluster changes;
    # A tenant's key is replaced, and bounds are taken away.
    rotated = common.cluster (lib.recursiveUpdate changes {
      idr.ceph.clients.one.key = common.key "client-app";
      idr.ceph.cluster = {
        pools.limited.quota.max_objects = "unlimited";
        fs.shared.subvolume_groups.tenants.subvolumes.one.size = "unlimited";
      };
    });
    # A tenant's service, which mounts its subvolume.
    service = name: declared: {
      imports = [top.self.modules.service.mesh declared.idr.ceph.clients.${name}.module common.manual];
      idr.mesh.id = tenants.${name};
      idr.ceph-client.${name}.mounts."/mnt/tenant" = {
        fs = "shared";
        subvolume = {
          group = "tenants";
          inherit name;
        };
      };
      process.argv = [(lib.getExe' pkgs.pkgsLinux.coreutils "sleep") "infinity"];
      systemd.service.serviceConfig.DynamicUser = true;
    };
    services = machine: ceph:
      lib.mapAttrs (name: _: service name ceph) (lib.filterAttrs (name: _: machines.${name} == machine) tenants);
  in {
    checks.ceph-tenants = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-tenants";

      nodes =
        lib.mapAttrs (name: local: {config, ...}: {
          imports = [(common.machine name)];
          system.services =
            {ceph = common.service declaration local;}
            // services name config.system.services.ceph;
          # Only Ceph and the tenants change: the mesh's etcd stays.
          specialisation.rotated.configuration.system.services = lib.mapAttrs (_: lib.mkForce) ({
              ceph = common.service rotated local;
            }
            // services name config.specialisation.rotated.configuration.system.services.ceph);
          environment.systemPackages = lib.concatLists (lib.mapAttrsToList (tenant: _: let
            client = config.system.services.${tenant}.idr.ceph-client.${tenant};
          in [
            # The tenant's access to the cluster, in its network.
            (pkgs.writeShellScriptBin "as-${tenant}" ''
              exec nsenter --net=/run/idr-mesh-netns/${tenant}/namespace -- \
                "$1" -c ${client.conf} --name ${client.entity} --keyring ${client.keyring.path} "''${@:2}"
            '')
            # A mount of a directory of the filesystem as the tenant.
            (pkgs.writeShellScriptBin "mount-as-${tenant}" ''
              exec nsenter --net=/run/idr-mesh-netns/${tenant}/namespace -- \
                mount.ceph "${tenant}@.shared=$1" "$2" -o conf=${client.conf}
            '')
          ]) (lib.filterAttrs (tenant: _: machines.${tenant} == name) tenants));
        })
        common.daemons;

      testScript =
        common.script
        + ''
          form_cluster((alpha, "one"), (beta, "two"))
          alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=120)

          with subtest("rules, profiles, pools and quotas are as declared"):
              alpha.wait_until_succeeds(admin + "osd pool ls detail --format json | jq -e '[.[] | select(.pool_name == \"limited\")][0].quota_max_objects == 2'", timeout=180)
              alpha.succeed(admin + "osd crush rule dump by-osd --format json | jq -e '[.steps[] | select(.op | test(\"choose\"))][0].type == \"osd\"'")
              alpha.succeed(admin + "osd erasure-code-profile get ec21 --format json | jq -e '.k == \"2\" and .m == \"1\" and .[\"crush-failure-domain\"] == \"osd\"'")
              rule = alpha.succeed(admin + "osd crush rule dump by-osd --format json | jq .rule_id").strip()
              alpha.succeed(admin + f"osd pool ls detail --format json | jq -e '[.[] | select(.pool_name == \"limited\")][0].crush_rule == {rule}'")
              alpha.succeed(admin + "osd pool ls detail --format json | jq -e '[.[] | select(.pool_name == \"coded\")][0] | .erasure_code_profile == \"ec21\" and .size == 3'")
              alpha.wait_until_succeeds(healthy, timeout=240)
              alpha.succeed("idr-ceph ceph rados --pool coded put coded /etc/hostname")
              alpha.succeed("idr-ceph ceph rados --pool coded get coded - | grep alpha")

          with subtest("each tenant has a subvolume of its own"):
              alpha.wait_until_succeeds(admin + "fs subvolume ls shared --group_name tenants --format json | jq -e '[.[].name] | sort == [\"one\", \"two\"]'", timeout=180)
              alpha.succeed(admin + "fs subvolume info shared one --group_name tenants --format json | jq -e '.bytes_quota == 67108864 and .pool_namespace == \"fsvolumens__tenants_one\"'")
              alpha.succeed(admin + "fs subvolume info shared two --group_name tenants --format json | jq -e '.bytes_quota == \"infinite\"'")
              started(alpha, "one", 240)
              started(beta, "two", 240)
              alpha.succeed("echo of-one > /mnt/tenant/file && sync")
              beta.succeed("echo of-two > /mnt/tenant/file && sync")
              alpha.succeed("grep of-one /mnt/tenant/file")

          with subtest("a tenant reaches neither the other's files nor its objects"):
              alpha.succeed("mkdir -p /mnt/other")
              alpha.fail("timeout 60 mount-as-one /volumes/tenants/two /mnt/other")
              alpha.fail("timeout 60 mount-as-one / /mnt/other")
              alpha.succeed("as-one rados --pool fs_data --namespace fsvolumens__tenants_one ls | grep -q .")
              alpha.fail("as-one rados --pool fs_data --namespace fsvolumens__tenants_two ls")
              alpha.fail("as-one rados --pool fs_data ls")
              alpha.fail("as-one rados --pool data ls")
              beta.succeed("as-two rados --pool fs_data --namespace fsvolumens__tenants_two ls | grep -q .")
              beta.fail("as-two rados --pool fs_data --namespace fsvolumens__tenants_one ls")

          with subtest("a tenant's new key is its mount's, and the bounds that leave are taken away"):
              attached = alpha.succeed("systemctl show one-ceph-one-attach.service --property=ActiveEnterTimestampMonotonic --value")
              switch("rotated")
              alpha.wait_until_succeeds(admin + """fs subvolume info shared one --group_name tenants --format json | jq -e '.bytes_quota == "infinite"'""", timeout=180)
              alpha.wait_until_succeeds(admin + """osd pool ls detail --format json | jq -e '[.[] | select(.pool_name == "limited")][0].quota_max_objects == 0'""", timeout=180)
              alpha.wait_until_succeeds("as-one rados --pool fs_data --namespace fsvolumens__tenants_one ls | grep -q .", timeout=180)
              alpha.wait_until_succeeds("grep of-one /mnt/tenant/file", timeout=120)
              started(alpha, "one", 120)
              # The kernel has the mount with the new key.
              assert alpha.succeed("systemctl show one-ceph-one-attach.service --property=ActiveEnterTimestampMonotonic --value") != attached
              # The other tenant's files were served throughout.
              beta.succeed("grep of-two /mnt/tenant/file")
        '';
    };
  };
}
