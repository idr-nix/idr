top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guestPkgs = pkgs.pkgsLinux;
    grafanaId = "9a9a9a9a9a9a";
    postgresId = "9a9a9a9a9a9b";
    ingressId = "9a9a9a9a9a9c";
    domain = "grafana.example.test";
    path = "/grafana";
    postgresPort = 5432;
    postgresData = "/var/lib/test-postgres/data";
    postgres = lib.getExe' guestPkgs.postgresql_18 "postgres";
    fleet = title:
      builtins.toFile "fleet.json" (builtins.toJSON {
        inherit title;
        panels = [];
      });
  in {
    checks.grafana-replicas = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      psk = {exec = "printf %s ${meshFixture.psk}";};
      grafanaRange = top.idr-lib.meshRange {
        ipv6Prefix = meshFixture.prefix;
        id = grafanaId;
      };
      datasource = name: {
        inherit name;
        uid = name;
        type = "grafana-testdata-datasource";
        access = "proxy";
      };
      # A data source with correlations that have no label and differ in a field.
      linked = fields:
        datasource "linked"
        // {
          correlations =
            map (field: {
              targetUID = "linked";
              config = {
                inherit field;
                target = {};
              };
            })
            fields;
        };
      contactPoint = name: extra: {
        inherit name;
        receivers = [
          ({
              uid = name;
              type = "webhook";
              settings.url = "http://127.0.0.1:9/hook";
            }
            // extra)
        ];
      };
      muteTiming = days: {
        name = "quiet";
        time_intervals = [
          ({
              times = [
                {
                  start_time = "00:00";
                  end_time = "01:00";
                }
              ];
            }
            // days)
        ];
      };
      replica = {
        system.services.grafana = {config, ...}: {
          imports = [top.self.modules.service.grafana];
          idr.mesh = {
            id = grafanaId;
            peers.${postgresId}.psk = psk;
          };
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress.routes = "http";
          };
          idr.secrets = {
            key.template = "public-test-grafana-key";
            hook.template = "public-test-hook-password";
            admin.template = "public-test-grafana-password";
          };
          idr.grafana = {
            provisioning = {
              primaryOrganization = "Operations";
              organizations = ["Support"];
            };
            replicas = {
              enable = true;
              inherit psk;
            };
            settings = {
              server = {
                inherit domain;
                enforce_domain = true;
                root_url = "https://${domain}${path}/";
              };
              database = {
                type = "postgres";
                host = "${postgresId}.mesh:${toString postgresPort}";
                name = "grafana";
                user = "grafana";
                ssl_mode = "disable";
              };
              security = {
                admin_password = config.idr.secrets.admin;
                secret_key = config.idr.secrets.key;
              };
            };
            provisioning.folder.permissions = [
              {
                role = "Viewer";
                permission = "View";
              }
            ];
            folders.ops.title = "Operations";
            dashboards.fleet = {
              file = fleet "Fleet";
              folder = "ops";
            };
            plugins = [guestPkgs.grafanaPlugins.grafana-lokiexplore-app];
            provision.plugins.apps = [
              {
                type = "grafana-lokiexplore-app";
                secureJsonData.token = config.idr.secrets.hook;
              }
            ];
            provision.datasources.datasources = [(datasource "original") (linked ["first" "second"])];
            provision.alerting = {
              muteTimes = [(muteTiming {weekdays = ["saturday"];})];
              contactPoints = [
                (contactPoint "primary" {})
                (contactPoint "operators" {
                  settings = {
                    url = "http://127.0.0.1:9/hook";
                    password = config.idr.secrets.hook;
                  };
                })
              ];
              policies = [
                {
                  receiver = "primary";
                  routes = [{receiver = "operators";}];
                }
              ];
            };
          };
        };
        # A later declaration: another title, the contact point, a mute timing's
        # days, a correlation and the settings of an app that Grafana always
        # enables gone, and a folder and a template added.
        specialisation.updated.configuration.system.services.grafana.idr.grafana = {
          provisioning.organizations = lib.mkForce ["Engineering"];
          settings.log.level = "warn";
          folders.extra.title = "Extra";
          folders.ops.permissions = [
            {
              role = "Viewer";
              permission = "Edit";
            }
          ];
          dashboards.fleet.file = lib.mkForce (fleet "Fleet v2");
          provision.datasources.datasources = lib.mkForce [(datasource "replacement") (linked ["first"])];
          provision.plugins = lib.mkForce {};
          provision.alerting = lib.mkForce {
            contactPoints = [(contactPoint "primary" {disableResolveMessage = true;})];
            policies = [{receiver = "primary";}];
            muteTimes = [(muteTiming {})];
            templates = [
              {
                orgId = 1;
                name = "updated";
                template = "{{ define \"updated\" }}v2{{ end }}";
              }
            ];
          };
        };
      };
    in {
      name = "grafana-replicas";
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];

      nodes = lib.mkMerge [
        (lib.genAttrs ["alpha" "beta" "gamma"] (_: replica))
        {
          gamma.system.services.grafana.idr.grafana.settings.log.level = lib.mkDefault "error";
          alpha = {nodes, ...}: {
            virtualisation.memorySize = lib.mkForce 2048;
            networking.firewall.filterForward = true;
            specialisation.first.configuration.system.services.grafana.idr.grafana.settings.log.level = "error";
            # OAuth disables the password sign-in the replicas exercise.
            idr.network.namespaces.charts = {};
            system.services.charts = {config, ...}: {
              imports = [top.self.modules.service.grafana];
              idr.network.join = "charts";
              idr.secrets.key.template = "public-test-charts-key";
              idr.secrets.client.template = "public-test-charts-client";
              idr.grafana.settings = {
                security.secret_key = config.idr.secrets.key;
                server.root_url = "https://${domain}/";
                "auth.generic_oauth" = {
                  enabled = true;
                  client_id = "charts";
                  client_secret = config.idr.secrets.client;
                  auth_url = "https://auth.example.test/api/oidc/authorization";
                };
              };
            };
            specialisation.first.configuration.system.services.charts.idr.grafana.settings = {
              server.root_url = lib.mkForce "https://${domain}/charts";
              server.serve_from_sub_path = true;
              "auth.generic_oauth".client_id = lib.mkForce "charts-next";
            };
            system.services.postgres = {
              imports = [top.self.modules.service.mesh];
              idr.mesh = {
                id = postgresId;
                peers.${grafanaId} = {
                  inherit psk;
                  inbound.postgresql = {
                    proto = "tcp";
                    port = postgresPort;
                  };
                };
                healthChecks.ready.tcp.port = postgresPort;
              };
              process.argv = [postgres "-D" postgresData "-p" (toString postgresPort) "-c" "listen_addresses=::" "-c" "unix_socket_directories=/run/test-postgres"];
              systemd.service.serviceConfig = {
                DynamicUser = true;
                StateDirectory = "test-postgres";
                RuntimeDirectory = "test-postgres";
                ExecStartPre = guestPkgs.writers.writeNu "test-postgres-init" ''
                  let data = "${postgresData}"
                  if not ($data | path join PG_VERSION | path exists) {
                    ^${lib.getExe' guestPkgs.postgresql_18 "initdb"} -D $data --username=grafana --no-locale --auth=trust
                    "host grafana grafana ${grafanaRange} trust\n" | save --append ($data | path join pg_hba.conf)
                    "CREATE DATABASE grafana;\n" | ^${postgres} --single -D $data postgres
                  }
                '';
              };
            };
            system.services.ingress = {
              imports = [nodes.beta.system.services.grafana.idr.envoy.gateways.public.module];
              idr.mesh.id = ingressId;
            };
          };
        }
      ];

      testScript = {nodes, ...}: let
        client = machine: let
          grafana = machine.system.services.charts.idr.grafana.settings;
        in
          builtins.toJSON {
            inherit (grafana."auth.generic_oauth") client_id;
            redirect_uris = ["${lib.removeSuffix "/" grafana.server.root_url}/login/generic_oauth"];
          };
      in
        meshFixture.script
        + ''
          import re
          import shlex
          from datetime import timedelta
          from urllib.parse import parse_qs, urlsplit

          def http(path, *args, port=3000, prefix="${path}"):
              return shlex.join([
                  "curl", "--noproxy", "*", "--fail", "--silent", "--show-error", "--max-time", "4",
                  "--header", "Host: ${domain}", *args, f"http://127.0.0.1:{port}{prefix}{path}",
              ])

          def check_oauth(prefix, client):
              alpha.wait_for_unit("charts.service")
              cmd = http("/login/generic_oauth", "--output", "/dev/null", "--write-out", "%{redirect_url}", prefix=prefix)
              redirect = alpha.succeed(inside(cmd, "charts"))
              query = parse_qs(urlsplit(redirect).query)
              assert query.get("client_id") == [client["client_id"]], redirect
              assert query.get("redirect_uri") == client["redirect_uris"], redirect

          def local(machine, path, *args):
              return machine.succeed(inside(http(path, *args), "grafana"))

          def ingress(path, *args):
              return alpha.succeed(inside(http(path, *args, port=80), "ingress"))

          clusters = "curl --fail --silent --show-error --max-time 4 --unix-socket /run/idr-envoy-ingress/admin http://admin/clusters"
          healthy = clusters + " | grep '^${grafanaId}-grafana::.*health_flags::healthy$' | wc -l"

          def healthy_endpoints(count):
              alpha.wait_until_succeeds(f"test \"$({healthy})\" = {count}", timeout=40)

          def dns_endpoints(machine, count):
              addresses = inside("getent ahostsv6 ${grafanaId}.mesh", "grafana") + " | awk '{print $1}' | sort -u | wc -l"
              machine.wait_until_succeeds(f"test \"$({addresses})\" = {count}", timeout=40)

          def gossip_members(machine, count):
              machine.wait_until_succeeds(
                  inside(http("/metrics"), "grafana")
                  + f" | grep -Fx 'grafana_alertmanager_cluster_members {count}'",
                  timeout=40,
              )

          def login(machine):
              headers = local(
                  machine, "/login", "--dump-header", "-", "--output", "/dev/null",
                  "--header", "Content-Type: application/json", "--data",
                  json.dumps({"user": "admin", "password": "public-test-grafana-password"}),
              )
              match = re.search(r"^set-cookie: (grafana_session=[^;]+);", headers, re.I | re.M)
              assert match, headers
              return match[1]

          def folder(uid, title):
              return ["--header", "Content-Type: application/json", "--data", json.dumps({"uid": uid, "title": title})]

          def grants(uid):
              items = json.loads(local(alpha, f"/api/folders/{uid}/permissions", "--cookie", cookie))
              return {(p.get("role"), p["userId"], p["teamId"], p["permissionName"]) for p in items if not p["inherited"]}

          def invocation(machine):
              return machine.succeed("systemctl show --property=InvocationID --value grafana.service").strip()

          def resources(machine, cookie):
              def read(path):
                  code, out = machine.execute(inside(http(path, "--cookie", cookie), "grafana"))
                  return json.loads(out) if code == 0 else None
              dashboard = read("/api/dashboards/uid/fleet")
              points = read("/api/v1/provisioning/contact-points") or []
              policy = read("/api/v1/provisioning/policies") or {}
              app = read("/api/plugins/grafana-lokiexplore-app/settings")
              return {
                  "sources": sorted(source["uid"] for source in read("/api/datasources") or []),
                  "receiver": policy.get("receiver"),
                  "routes": [route["receiver"] for route in policy.get("routes") or []],
                  "title": dashboard and dashboard["dashboard"]["title"],
                  "contact points": sorted(point["name"] for point in points),
                  "muted resolutions": sorted(point["name"] for point in points if point.get("disableResolveMessage")),
                  "templates": sorted(template["name"] for template in read("/api/v1/provisioning/templates") or []),
                  "quiet days": [timing["time_intervals"][0].get("weekdays") for timing in read("/api/v1/provisioning/mute-timings") or []],
                  "correlations": sorted(link["config"]["field"] for link in (read("/api/datasources/correlations") or {}).get("correlations", [])),
                  "app": app and (app["enabled"], list(app["secureJsonFields"])),
              }

          def provisioned(machine, cookie, expected):
              def check(_):
                  found = resources(machine, cookie)
                  return found == expected
              retry(check, timeout=timedelta(seconds=120))

          def provision_metric(machine, name):
              return machine.succeed(f"awk '$1 == \"idr_grafana_provision_{name}\" {{print $2}}' /run/grafana-grafana/provision.prom").strip()

          base = {
              "title": "Fleet", "contact points": ["operators", "primary"], "templates": [],
              "sources": ["linked", "original"], "receiver": "primary", "routes": ["operators"], "muted resolutions": [],
              "quiet days": [["saturday"]], "correlations": ["first", "second"], "app": (True, ["token"]),
          }
          updated = {
              "title": "Fleet v2", "contact points": ["primary"], "templates": ["updated"],
              "sources": ["linked", "replacement"], "receiver": "primary", "routes": [], "muted resolutions": ["primary"],
              "quiet days": [None], "correlations": ["first"], "app": (True, []),
          }

          with subtest("a deployment starts the first replica without its peers"):
              alpha.start()
              alpha.wait_for_unit("idr-etcd-rbac-main.service")
              for unit in ("grafana.service", "grafana-provision.service", "multi-user.target"):
                  alpha.wait_until_succeeds(f"systemctl is-active {unit}", timeout=120)
              check_oauth("", ${client nodes.alpha})
              first = invocation(alpha)
              alpha.succeed("/run/booted-system/specialisation/first/bin/switch-to-configuration test", timeout=120)
              assert invocation(alpha) != first
              check_oauth("/charts", ${client nodes.alpha.specialisation.first.configuration})
              healthy_endpoints(1)
              gossip_members(alpha, 1)

          start_all()
          for machine in members.values():
              machine.wait_until_succeeds("systemctl is-active grafana.service", timeout=90)
          healthy_endpoints(3)
          dns_endpoints(beta, 2)
          for machine in members.values():
              gossip_members(machine, 3)

          with subtest("replicas share data and sessions"):
              cookie = login(alpha)
              assert json.loads(local(beta, "/api/user", "--cookie", cookie))["login"] == "admin"
              saved = json.loads(local(alpha, "/api/folders", "--cookie", cookie, *folder("shared", "Shared")))
              assert saved["uid"] == "shared"
              assert json.loads(local(beta, "/api/folders/shared", "--cookie", cookie))["title"] == "Shared"
              assert json.loads(ingress("/api/folders/shared", "--cookie", cookie))["title"] == "Shared"

          with subtest("the replicas apply the declared resources through the API"):
              provisioned(gamma, cookie, base)
              def organizations():
                  return {org["name"]: org["id"] for org in json.loads(local(beta, "/api/orgs", "--cookie", cookie))}
              orgs = organizations()
              assert orgs["Operations"] == 1 and orgs["Support"] != 1, orgs
              for machine in members.values():
                  machine.wait_until_succeeds("grep -Fx 'idr_grafana_provision_current 1' /run/grafana-grafana/provision.prom", timeout=90)
              writer = "grep -q '^idr_grafana_provision_last_success_timestamp_seconds ' /run/grafana-grafana/provision.prom"
              retry(lambda _: sum(machine.execute(writer)[0] == 0 for machine in members.values()) == 1, timeout_seconds=60)
              managed = json.loads(local(alpha, "/apis/dashboard.grafana.app/v1/namespaces/default/dashboards/fleet", "--cookie", cookie))["metadata"]["annotations"]
              assert managed["grafana.app/managedBy"] == "kubectl" and managed["grafana.app/managerId"] == "provisioned", managed

          with subtest("the next pass restores the managed folders and leaves other grants alone"):
              def post(path, body):
                  return json.loads(local(alpha, path, "--cookie", cookie, "--json", json.dumps(body)))

              viewer = post("/api/admin/users", {"name": "Viewer", "login": "viewer", "password": "viewer-pass", "OrgId": 1})["id"]
              team = post("/api/teams", {"name": "Operators"})["teamId"]
              assert grants("provisioned") == {("Viewer", 0, 0, "View")}
              assert not grants("ops")
              post("/api/folders/provisioned/permissions", {"items": []})
              assert not grants("provisioned")
              manual = {"items": [{"userId": viewer, "permission": 2}, {"teamId": team, "permission": 1}]}
              for uid in ("ops", "shared"):
                  post(f"/api/folders/{uid}/permissions", manual)
                  assert grants(uid) == {(None, viewer, 0, "Edit"), (None, 0, team, "View")}

              path = "/apis/folder.grafana.app/v1/namespaces/default/folders/ops"
              edited = json.loads(local(alpha, path, "--cookie", cookie))
              edited["spec"]["title"] = "Edited"
              edited["metadata"]["annotations"]["grafana.app/managerAllowsEdits"] = "true"
              changed = json.loads(local(alpha, path, "--cookie", cookie, "--request", "PUT", "--json", json.dumps(edited)))
              assert changed["spec"]["title"] == "Edited" and changed["metadata"]["annotations"]["grafana.app/managerAllowsEdits"] == "true"
              leader = next(machine for machine in members.values() if machine.execute(writer)[0] == 0)
              leader.succeed("systemctl restart grafana-provision.service")
              restored = json.loads(local(alpha, path, "--cookie", cookie))
              assert restored["spec"]["title"] == "Operations" and "grafana.app/managerAllowsEdits" not in restored["metadata"]["annotations"]
              assert grants("provisioned") == {("Viewer", 0, 0, "View")}
              assert not grants("ops")
              assert grants("shared") == {(None, viewer, 0, "Edit"), (None, 0, team, "View")}
              assert resources(alpha, cookie) == base

          with subtest("switching all three replicas keeps reads and writes available"):
              before = {name: invocation(machine) for name, machine in members.items()}
              written = set()
              for machine in members.values():
                  machine.succeed(
                      "systemd-run --no-block --unit=grafana-rollout --property=Type=oneshot --property=RemainAfterExit=yes "
                      "/run/booted-system/specialisation/updated/bin/switch-to-configuration test"
                  )

              def rollout_finished(_):
                  assert json.loads(ingress("/api/folders/shared", "--cookie", cookie))["title"] == "Shared"
                  done = True
                  draining = []
                  for name, machine in members.items():
                      state = machine.succeed("systemctl show --property=SubState --value grafana-rollout.service").strip()
                      assert state != "failed", machine.succeed("journalctl -u grafana-rollout.service --no-pager")
                      done = done and state == "exited"
                      code, _ = machine.execute("jq -e '(.action == \"restart\" or .action == \"try-restart\") and .phase == \"draining\"' /run/idr-mesh-roll/grafana/result.json")
                      if code == 0:
                          draining.append(name)
                  if len(draining) == 1 and draining[0] not in written and int(alpha.succeed(healthy)) == 2:
                      name = draining[0]
                      uid = f"rollout-{name}"
                      result = json.loads(ingress("/api/folders", "--cookie", cookie, *folder(uid, uid)))
                      assert result["uid"] == uid
                      written.add(name)
                  return done

              retry(rollout_finished, timeout=timedelta(seconds=200))
              assert written == set(members), written
              healthy_endpoints(3)
              for name, machine in members.items():
                  assert invocation(machine) != before[name]
                  gossip_members(machine, 3)
                  uid = f"rollout-{name}"
                  assert json.loads(local(machine, f"/api/folders/{uid}", "--cookie", cookie))["uid"] == uid
              provisioned(beta, cookie, updated)
              revised = organizations()
              assert revised["Support"] == orgs["Support"] and "Engineering" in revised, revised
              assert grants("ops") == {("Viewer", 0, 0, "Edit")}
              post("/api/dashboards/db", {"dashboard": {"uid": "handmade", "title": "Hand made", "panels": []}, "folderUid": "extra"})

          with subtest("a rollback on one replica wins"):
              # The deployment of the older declaration to beta alone, which
              # beta receives last.
              beta.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=300)
              provisioned(alpha, cookie, base)
              assert organizations() == revised
              assert provision_metric(beta, "current") == "1"
              assert not grants("ops")
              inherited = json.loads(local(beta, "/api/folders/ops", "--user", "viewer:viewer-pass"))
              assert inherited["parentUid"] == "provisioned" and not inherited["canEdit"]

          with subtest("other replicas accept sign-ins while a stale replica stops and starts"):
              alpha.succeed("systemctl stop grafana.service", timeout=60)
              healthy_endpoints(2)
              dns_endpoints(beta, 1)
              gossip_members(beta, 2)
              new_cookie = login(gamma)
              assert json.loads(local(beta, "/api/folders/shared", "--cookie", new_cookie))["title"] == "Shared"
              assert json.loads(ingress("/api/folders", "--cookie", new_cookie, *folder("while-stopped", "While stopped")))["uid"] == "while-stopped"
              alpha.succeed("systemctl start grafana.service grafana-provision.service", timeout=120)
              healthy_endpoints(3)
              assert provision_metric(alpha, "current") == "0"
              assert resources(gamma, cookie) == base
              # What a user made stays, and its folder where viewers see it.
              assert json.loads(local(gamma, "/api/folders/shared", "--cookie", cookie))["title"] == "Shared"
              assert json.loads(local(gamma, "/api/folders/extra", "--user", "viewer:viewer-pass"))["parentUid"] == "provisioned"
              local(gamma, "/api/dashboards/uid/handmade", "--user", "viewer:viewer-pass")
        '';
    });
  };
}
