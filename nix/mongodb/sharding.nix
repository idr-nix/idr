top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mongodb-sharding = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      value = text: {
        exec = "printf %s ${lib.escapeShellArg text}";
        secrets = {};
      };
      psk = value meshFixture.psk;
      gatewayId = "c0c0c0c0c0c0";
      people = pkgs.runCommand "mongodb-people" {nativeBuildInputs = [pkgs.step-cli];} ''
        mkdir $out && cd $out
        export STEPPATH=$TMPDIR/step
        step certificate create People root.crt root.key --profile root-ca --no-password --insecure --not-after 87600h
        for group in analysts guests; do
          step certificate create alice@example.test "$group.crt" "$group.key" --profile leaf --ca root.crt --ca-key root.key \
            --san "urn:idr:group:$group" --no-password --insecure --not-after 87600h
          cat "$group.crt" "$group.key" > "$group.pem"
        done
      '';
      ids = {
        catalog = "aaaa11111111";
        first = "aaaa22222222";
        second = "aaaa33333333";
        router = "aaaa44444444";
      };
      connection = name: "${name}/${name}.${ids.${name}}.mesh:27017";
      component = name: {
        imports = [top.self.modules.service.mongodb];
        idr.mesh = {
          id = ids.${name};
          peers = lib.genAttrs (lib.attrValues ids) (_: {
            inherit psk;
            inbound.mongodb = {
              proto = "tcp";
              port = 27017;
            };
          });
        };
        idr.mongodb = {
          adminPassword = value "alpha-secret";
          memberKeys = [(value "SampleClusterKey")];
          exporter.password = value "metrics-${name}";
        };
      };
      # The replica-set check covers three voting members. Keep the catalog
      # and the two shards small here to exercise routing on the same VMs.
      server = name: {
        imports = [(component name)];
        idr.mesh.instanceName = name;
        idr.mongodb = {
          initialMembers = 1;
          settings = {
            replication.replSetName = name;
            sharding.clusterRole =
              if name == "catalog"
              then "configsvr"
              else "shardsvr";
            storage.wiredTiger.engineConfig.cacheSizeGB = 0.25;
          };
        };
      };
      router = {
        imports = [(component "router")];
        idr.envoy.gateways.team = {
          id = gatewayId;
          inherit psk;
          ingress.certificates.tls-db = ../postgresql/checks/fixtures/db.enc.json;
        };
        idr.mongodb.gateways.team = {
          ca = "${people}/root.crt";
          groups = ["analysts"];
        };
        idr.mongodb.users.alice = {
          password = value "personal";
          roles = [
            {
              role = "read";
              db = "shop";
            }
          ];
        };
        idr.mongodb = {
          settings.sharding.configDB = connection "catalog";
          sharding = {
            shards = lib.genAttrs ["first" "second"] (name: {
              connection = connection name;
              zones = [name];
            });
            databases.shop = {
              primaryShard = "first";
              collections.orders = {
                shardKey = [{region = 1;}];
                zones = [
                  {
                    zone = "second";
                    min.region = 10;
                    max.region = 20;
                  }
                ];
              };
            };
          };
          clients.shop = {
            meshId = "aaaa55555555";
            inherit psk;
            password = value "shop-test";
            roles = [
              {
                role = "readWrite";
                db = "shop";
              }
            ];
          };
        };
      };
    in {
      name = "mongodb-sharding";
      imports = [
        (lib.modules.importApply ../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      defaults.virtualisation.memorySize = lib.mkForce 3072;
      nodes.alpha.networking.extraHosts = "192.168.1.2 db.example.test";
      nodes.alpha.system.services = {
        catalog = {
          imports = [(server "catalog")];
          systemd.service.wantedBy = lib.mkOverride 900 [];
        };
        shop = {
          imports = [nodes.beta.system.services.router.idr.mongodb.clients.shop.module];
          idr.mesh.id = "aaaa55555555";
          process.argv = [(lib.getExe' pkgs.pkgsLinux.coreutils "sleep") "infinity"];
          systemd.service.serviceConfig.DynamicUser = true;
        };
      };
      nodes.beta.networking.firewall.filterForward = true;
      nodes.beta.system.services = {
        first = server "first";
        ingress = {
          imports = [top.self.modules.service.envoy nodes.gamma.system.services.router.idr.mongodb.gateways.team.module];
          idr.mesh.id = gatewayId;
          idr.network.links.physical.publish.mongodb = {
            proto = "tcp";
            sources = top.idr-lib.allNetworks;
            port = 27017;
          };
          idr.envoy.resources.listeners = [
            {
              name = "mongodb";
              address.socket_address = {
                address = "::";
                port_value = 27017;
                ipv4_compat = true;
              };
              listener_filters = [
                {
                  name = "envoy.filters.listener.tls_inspector";
                  typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.listener.tls_inspector.v3.TlsInspector";
                }
              ];
              filter_chain_matcher.matcher_tree = {
                input = {
                  name = "server-name";
                  typed_config."@type" = "type.googleapis.com/envoy.extensions.matching.common_inputs.network.v3.ServerNameInput";
                };
                custom_match = {
                  name = "domains";
                  typed_config."@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                };
              };
            }
          ];
        };
        inherit router;
      };
      nodes.gamma.system.switch.enable = true;
      nodes.gamma.system.services = {
        second = server "second";
        inherit router;
      };
      testScript =
        meshFixture.script
        + ''
          setup_mesh()
          report = "/run/idr-mesh-readiness/router/status.json"
          with subtest("A router is active and unready while it waits for the catalog"):
              gamma.wait_for_unit("router.service", timeout=120)
              gamma.wait_for_unit("multi-user.target", timeout=120)
              gamma.succeed("/run/current-system/bin/switch-to-configuration test", timeout=60)
              gamma.succeed("test $(systemctl show router -P SubState) = running")
              gamma.wait_until_succeeds(f"jq -e '.ready == false' {report}", timeout=10)
              alpha.succeed("systemctl start catalog.service")
          alpha.wait_for_unit("shop.service")
          for machine in [beta,gamma]:
              machine.wait_until_succeeds(f"jq -e .ready {report}")
          client="${nodes.alpha.system.services.shop.idr.mongodb-client.shop.url}"
          shell="${lib.getExe' pkgs.pkgsLinux.mongosh "mongosh"}"
          alpha.wait_until_succeeds(inside(f"{shell} '{client}' -u shop -p shop-test --quiet --eval 'db.orders.insertOne({{region:14}})'","shop"))
          check = inside(f"{shell} --quiet -u idr -p alpha-secret --authenticationDatabase admin --eval 'if(!db.getSiblingDB(\"config\").tags.findOne({{ns:\"shop.orders\",tag:\"second\"}})) quit(1)'","router")
          gamma.succeed(check)
          for machine, service in [(alpha, "catalog"), (gamma, "router")]:
              machine.wait_until_succeeds(inside("curl --noproxy '*' -fsS 'http://127.0.0.1:9216/metrics'", service) + " | grep -E '^mongodb_up.* 1$'")
          beta.wait_for_unit("ingress.service")
          def person(group, password="personal"):
              return (f"{shell} 'mongodb://db.example.test/shop?tls=true&authSource=admin&serverSelectionTimeoutMS=5000' "
                      f"--tlsCAFile ${../postgresql/checks/fixtures/ca.pem} --tlsCertificateKeyFile ${people}/{group}.pem "
                      f"--quiet -u alice -p {password} --eval 'if(!db.orders.findOne({{region:14}})) quit(1)'")
          alpha.wait_until_succeeds(person("analysts"), timeout=60)
          alpha.fail(person("guests"), person("analysts", "wrong"))
          beta.succeed("systemctl stop router")
          alpha.wait_until_succeeds(inside(f"{shell} '{client}' -u shop -p shop-test --quiet --eval 'if(!db.orders.findOne({{region:14}})) quit(1)'","shop"))
        '';
    });
  };
}
