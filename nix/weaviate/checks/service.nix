top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.weaviate = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      value = text: {exec = "printf %s ${lib.escapeShellArg text}";};
      psk = value meshFixture.psk;
      shopId = "ab0000000001";
      clusterId = "ab0000000002";
      singleId = "ab0000000003";
      generated = sopsFile: {
        inherit sopsFile;
        format = "json";
        key = "password";
        generate.password = {};
      };
      first = generated ../../testing/fixtures/runtime-secrets/generated.enc.json;
      second = generated ../../testing/fixtures/runtime-secrets/promoted.enc.json;
      adminKey = "public-test-admin";
      otherKey = "public-test-other";
      permissions = [
        {
          action = "read_data";
          data.collection = "Notes";
        }
        {
          action = "read_collections";
          collections.collection = "Notes";
        }
      ];
      database = name: id: key: {
        imports = [top.self.modules.service.weaviate];
        idr.mesh.id = id;
        idr.dataDirs.default.path = "/srv/${name}";
        idr.weaviate = {
          settings.AUTHORIZATION_RBAC_ROOT_USERS = name;
          clients.${name} = {
            meshId = shopId;
            inherit psk;
            keys = lib.mkDefault {first = key;};
          };
        };
      };
      application = {config, ...}: let
        clients = config.idr.weaviate-client;
      in {
        process.argv = ["${pkgs.pkgsLinux.coreutils}/bin/sleep" "infinity"];
        systemd.service.serviceConfig = {
          DynamicUser = true;
          LoadCredential = lib.mapAttrsToList (name: client: "${name}:${client.apiKey.path}") (removeAttrs clients ["single"]);
        };
      };
      shop = machine: {config, ...}: let
        refresh = "${pkgs.pkgsLinux.coreutils}/bin/install -m 600 ${config.idr.weaviate-client.single.apiKey.path} /run/shop/single";
      in {
        imports = [
          application
          nodes.alpha.system.services.vectors.idr.weaviate.clients.vectors.module
          machine.system.services.single.idr.weaviate.clients.single.module
        ];
        idr.mesh.id = shopId;
        idr.weaviate-client.single.onChange = "reload";
        systemd.service.serviceConfig = {
          RuntimeDirectory = "shop";
          ExecStartPre = refresh;
          ExecReload = refresh;
        };
      };
      endpoints = lib.mapAttrs (_: lib.getAttrs ["host" "port" "grpcPort"]) (
        nodes.gamma.system.services.shop.idr.weaviate-client
        // nodes.beta.system.services.reader.idr.weaviate-client
      );
      updated = {
        idr.mesh = {
          id = "ab0000000004";
          enable = false;
        };
        idr.weaviate.provision = {
          collections.Notes.properties = [
            {
              name = "title";
              dataType = ["text"];
            }
          ];
          grants.db.reader = lib.mkForce [];
        };
      };
    in {
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      name = "weaviate";
      defaults = {
        virtualisation.memorySize = lib.mkForce 2048;
        system.services.vectors = {config, ...}: {
          imports = [(database "vectors" clusterId (value "public-test-cluster"))];
          idr.secrets.members = value "public-test-members";
          idr.weaviate.settings = {
            CLUSTER_BASIC_AUTH_USERNAME = "members";
            CLUSTER_BASIC_AUTH_PASSWORD = config.idr.secrets.members;
          };
          idr.weaviate.cluster = {
            enable = true;
            inherit psk;
          };
          idr.weaviate.provision = {
            apiKey = config.idr.weaviate.clients.vectors.keys.first;
            collections.Notes = {
              vectorizer = "none";
              replicationConfig.factor = 3;
            };
          };
        };
      };
      nodes.alpha.imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
      nodes.beta = nixos: {
        idr.network.namespaces.library = {};
        system.services.library = {config, ...}: {
          imports = [top.self.modules.service.weaviate];
          idr.network.join = "library";
          idr.dataDirs.default.path = "/srv/library";
          idr.weaviate = {
            settings.AUTHORIZATION_RBAC_ROOT_USERS = "admin";
            clients = {
              admin.keys.first = value adminKey;
              reader.keys.first = value "public-test-reader";
              other.keys.first = value otherKey;
            };
            provision = {
              apiKey = config.idr.weaviate.clients.admin.keys.first;
              collections.Notes.vectorizer = "none";
              roles.notes-reader = {inherit permissions;};
              grants.db.reader = ["notes-reader"];
            };
          };
        };
        system.services.reader = {
          imports = [application nixos.config.system.services.library.idr.weaviate.clients.reader.module];
          idr.network.join = "library";
        };
        system.services.single = {
          imports = [(database "single" singleId first)];
          idr.weaviate = {
            port = 18080;
            grpcPort = 50052;
            clients.manual = {
              user = "single";
              keys = lib.mkDefault {old = value "public-test-manual";};
            };
          };
        };
        specialisation = {
          overlap.configuration.system.services = {
            single.idr.weaviate.clients = {
              single.keys.first = second;
              manual = {
                keys = {
                  old = value "public-test-manual";
                  replacement = value "public-test-replacement";
                };
                activeKey = "replacement";
              };
            };
            library = updated;
          };
          retired.configuration.system.services = {
            single.idr.weaviate.clients = {
              single.keys.first = second;
              manual.keys.replacement = value "public-test-replacement";
            };
            library = {
              imports = [updated];
              idr.weaviate.provision.strict = true;
            };
          };
        };
      };
      nodes.gamma = {
        system.services.shop = shop nodes.beta;
        specialisation.rotated.configuration.system.services.shop =
          lib.mkForce (shop nodes.beta.specialisation.overlap.configuration);
      };

      testScript = ''
        ${meshFixture.script}
        import base64
        import struct

        endpoints = json.loads('${builtins.toJSON endpoints}')

        item = "94180543-355a-4896-98a3-d1449e90c001"

        def ready(machine, name):
            machine.wait_until_succeeds(f"jq -e .ready /run/idr-mesh-readiness/{name}/status.json", timeout=90)

        def credential(name):
            if name == "single":
                return gamma.succeed("cat /run/shop/single").strip()
            return gamma.succeed(inside(f"cat /run/credentials/shop.service/{name}", "shop")).strip()

        def rest(name, route, key, data=None, status=False):
            endpoint = endpoints[name]
            url = f"http://{endpoint['host']}:{endpoint['port']}/v1/{route}"
            auth = f"-H 'Authorization: Bearer {key}'" if key else ""
            body = f"-H 'Content-Type: application/json' -d '{json.dumps(data)}'" if data else ""
            response = "-o /dev/null -w '%{http_code}'" if status else "-f"
            return inside(f"curl -gsS --max-time 10 {response} {auth} {body} {url}", "reader" if name == "reader" else "shop")

        def seed(name, key, replicas):
            gamma.wait_until_succeeds(rest(name, "nodes", key)
                + f" | jq -e '.nodes | length == {replicas} and all(.status == \"HEALTHY\")'", timeout=60)
            denied = gamma.succeed(rest(name, "schema", None, status=True))
            assert denied == "401", denied
            if name == "single":
                gamma.succeed(rest(name, "schema", key, {"class": "Notes", "vectorizer": "none"}))
            else:
                gamma.wait_until_succeeds(rest(name, "schema/Notes", key)
                    + f" | jq -e '.replicationConfig.factor == {replicas}'", timeout=60)
            for object_id, vector in [("94180543-355a-4896-98a3-d1449e90c000", [0, 1]), (item, [1, 0])]:
                gamma.succeed(rest(name, "objects?consistency_level=ALL", key, {
                    "class": "Notes", "id": object_id,
                    "properties": {}, "vector": vector,
                }))

        def search(name, key):
            endpoint = endpoints[name]
            vector = base64.b64encode(struct.pack("<ff", 1, 0.1)).decode()
            query = {"collection": "Notes", "nearVector": {"vectors": [{"vectorBytes": vector}]},
                     "metadata": {"uuid": True}, "limit": 1}
            command = inside(
                "${lib.getExe pkgs.pkgsLinux.grpcurl} -plaintext -max-time 10 "
                "-import-path ${pkgs.pkgsLinux.weaviate.src}/grpc/proto -proto v1/weaviate.proto "
                f"-H 'authorization: Bearer {key}' -d '{json.dumps(query)}' "
                f"{endpoint['host']}:{endpoint['grpcPort']} weaviate.v1.Weaviate/Search",
                "shop",
            )
            gamma.wait_until_succeeds(command + f" | jq -e '.results[0].metadata.id == \"{item}\"'", timeout=45)

        def deploy(machine, generation):
            machine.succeed(f"/run/booted-system/specialisation/{generation}/bin/switch-to-configuration test", timeout=90)

        def local(route, data=None):
            return rest("reader", route, "${adminKey}", data)

        def access(key, code):
            read = rest("reader", f"objects/Notes/{item}", key, status=True)
            beta.wait_until_succeeds(read + f" | grep -Fx {code}", timeout=45)

        with subtest("the shop writes vectors over REST and searches over gRPC"):
            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            gamma.wait_for_unit("shop.service")
            for machine in members.values():
                ready(machine, "vectors")
            ready(beta, "single")
            shared = credential("vectors")
            first = credential("single")
            assert first != shared
            seed("vectors", shared, 3)
            seed("single", first, 1)
            search("vectors", shared)
            search("single", first)
            alpha.succeed(inside("curl -fsS http://127.0.0.1:2112/metrics | grep '^weaviate_vector_index_memory_allocation_rejected_total '", "vectors"))

        with subtest("the cluster serves through loss of a voter and both databases return with their data"):
            beta.succeed("sync")
            beta.crash()
            search("vectors", shared)
            beta.start()
            beta.wait_for_unit("network.target", timeout=120)
            ready(beta, "vectors")
            ready(beta, "single")
            search("single", first)
            gamma.wait_until_succeeds(rest("vectors", "nodes", shared)
                + " | jq -e '.nodes | length == 3 and all(.status == \"HEALTHY\")'", timeout=60)

        with subtest("a private namespace serves declared and manually granted users without the mesh"):
            beta.wait_for_unit("reader.service")
            invocation = "systemctl show library.service -P InvocationID"
            reader = beta.succeed(inside("cat /run/credentials/reader.service/reader", "reader")).strip()
            beta.wait_until_succeeds(local("schema/Notes"), timeout=60)
            before = beta.succeed(invocation)
            beta.fail("test -e /run/idr-mesh-agent/registered/library")
            beta.succeed(local("schema", {"class": "Other", "vectorizer": "none"}))
            for collection in ("Notes", "Other"):
                beta.succeed(local("objects", {"class": collection, "id": item, "properties": {}, "vector": [1, 0]}))
            beta.succeed(local("authz/roles", {"name": "manual", "permissions": json.loads('${builtins.toJSON permissions}')}))
            beta.succeed(local("authz/users/other/assign", {"roles": ["manual", "viewer"], "userType": "db"}))
            access(reader, 200)
            access("${otherKey}", 200)

        with subtest("a client reloads the promoted key before the server switches"):
            shop_invocation = "systemctl show shop.service -P InvocationID"
            running = gamma.succeed(shop_invocation).strip()
            deploy(gamma, "rotated")
            second = credential("single")
            assert second != first
            assert running and gamma.succeed(shop_invocation).strip() == running
            search("single", second)

        with subtest("the old key still works and an explicit revocation preserves other users"):
            deploy(beta, "overlap")
            access(reader, 403)
            access("${otherKey}", 200)
            beta.wait_until_succeeds(local("schema/Notes") + """ | jq -e '.properties | any(.name == "title")'""", timeout=45)
            assert beta.succeed(invocation) == before
            beta.fail("test -e /run/idr-mesh-agent/registered/library")
            search("single", first)
            search("single", second)
            search("single", "public-test-manual")
            search("single", "public-test-replacement")

        with subtest("strict provisioning preserves data while the old key and unmanaged access are retired"):
            deploy(beta, "retired")
            access("${otherKey}", 403)
            removed = rest("reader", "authz/roles/manual", "${adminKey}", status=True)
            beta.wait_until_succeeds(removed + " | grep -Fx 404", timeout=45)
            beta.succeed(local("authz/roles/notes-reader"))
            for collection in ("Notes", "Other"):
                saved = json.loads(beta.succeed(local(f"objects/{collection}/{item}?include=vector")))
                assert saved["vector"] == [1, 0], saved
            assert beta.succeed(invocation) == before
            search("single", second)
            assert gamma.succeed(rest("single", "schema", "public-test-manual", status=True)) == "401"

        with subtest("the generated predecessor expires without another deployment"):
            beta.wait_for_unit("idr-secrets-expire.service")
            deadline = json.loads(beta.succeed("cat /run/idr-secrets-expiry.json"))["state"]
            search("single", first)
            beta.succeed(f"date -s @{deadline // 10**9 + 2}")
            gamma.wait_until_succeeds(rest("single", "schema", first, status=True) + " | grep -Fx 401", timeout=60)
            search("single", second)
      '';
    });
  };
}
