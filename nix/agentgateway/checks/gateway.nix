top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    domain = "api.example.test";
    # The name that applications call the gateway by.
    name = "llm.example.test";
    hosts = {
      alpha.address = "2001:db8:1::1";
      beta.address = "2001:db8:1::2";
    };
    gatewayId = "666666666666";
    chatId = "777777777777";
    otherId = "888888888888";
    toolsId = "999999999999";
    # The provider's keys, which only the gateway has.
    providerKey = "public-test-provider-key";
    rotatedKey = "public-test-provider-key-rotated";
    # A key of the provider that an application brings itself.
    ownKey = "public-test-application-key";
    # The hash of the password `public-test-ui` of the UI's user `admin`, as
    # htpasswd writes it.
    uiHash = "$2y$05$uxEMxDh5eEFu/tXNoU4ASuddnUM0L9Bp4ZRZwRRD3nGTy0lYdRsg.\n";
    # A CA and the stand-in provider's certificate, made for this test only.
    pki = pkgsLinux.runCommand "agentgateway-pki" {nativeBuildInputs = [pkgsLinux.openssl];} ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj /CN=agentgateway-test-ca -keyout ca.key -out $out/ca.pem
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -subj /CN=${domain} -keyout $out/api.key -out api.csr
      printf 'subjectAltName=DNS:${domain}\n' > extensions
      openssl x509 -req -in api.csr -CA $out/ca.pem -CAkey ca.key -CAcreateserial -days 3650 \
        -extfile extensions -out $out/api.pem
    '';
    python = pkgsLinux.python3.withPackages (packages: [packages.mcp]);
    # An MCP server with a tool that adds, and one that answers once the test
    # lets it.
    tools = pkgsLinux.writeText "tools.py" ''
      import asyncio
      import os

      from mcp.server.mcpserver import MCPServer

      mcp = MCPServer("tools")


      @mcp.tool()
      def add(a: int, b: int) -> int:
          """Add two numbers."""
          return a + b


      @mcp.tool()
      async def hold() -> str:
          """Wait for the test."""
          print("holding", flush=True)
          while not os.path.exists("/run/release-hold"):
              await asyncio.sleep(0.1)
          return "released"


      mcp.run(transport="streamable-http", host="::", port=8000)
    '';
    # Lists the tools of an MCP server, and calls the one that adds, or the
    # one that holds.
    client = pkgsLinux.writeText "client.py" ''
      import asyncio
      import sys

      from mcp import ClientSession
      from mcp.client.streamable_http import streamable_http_client


      async def main():
          async with streamable_http_client(sys.argv[1]) as (read, write):
              async with ClientSession(read, write) as session:
                  await session.initialize()
                  listed = await session.list_tools()
                  names = [tool.name for tool in listed.tools]
                  print(",".join(names))
                  tool, arguments = ("hold", {}) if "hold" in sys.argv else ("add", {"a": 2, "b": 3})
                  result = await session.call_tool(next(name for name in names if name.endswith(tool)), arguments)
                  print(result.content[0].text)


      asyncio.run(main())
    '';
    idle = {
      process.argv = [(lib.getExe' pkgsLinux.coreutils "sleep") "infinity"];
      systemd.service = {
        wantedBy = lib.mkOverride 900 [];
        serviceConfig.DynamicUser = true;
      };
    };
  in {
    checks.agentgateway-coraza = pkgs.testers.runNixOSTest (import ./coraza.nix {
      inherit top lib;
      pkgs = pkgsLinux;
    });

    checks.agentgateway-gateway = pkgs.testers.runNixOSTest ({
      config,
      meshFixture,
      ...
    }: let
      promql = import ../../telemetry/checks/promql.nix {inherit lib;};
      collected = config.nodes.beta.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.gateway;
      # Where the collector on the gateway's machine reads the statistics.
      statistics = collected.metrics.agentgateway;
      # The mesh addresses of a service's instances, for a rule by source.
      range = id:
        top.idr-lib.meshRange {
          ipv6Prefix = meshFixture.prefix;
          inherit id;
        };
      # A model of the stand-in provider, for one application, with a key.
      model = id: application: key: {
        inherit id;
        name = "gpt-${id}";
        provider = "openAI";
        params = {
          model = "gpt-test";
          apiKey.file = key;
          hostOverride = "[${hosts.alpha.address}]:443";
        };
        backendTLS = {
          root = "${pki}/ca.pem";
          hostname = domain;
        };
        authorization.rules = [''cidr("${range application}").containsIP(source.address)''];
      };
      shared = meshFixture.secret "provider-key";
      # An application that calls the gateway by its name.
      application = id: {
        imports = [top.self.modules.service.mesh idle];
        idr.mesh = {
          inherit id;
          peers.${gatewayId} = {
            psk = meshFixture.secret "psk";
            names = [name];
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "agentgateway-gateway";

      nodes = lib.mkMerge [
        (lib.mapAttrs (_: host: {
            networking.interfaces.eth1.ipv6.addresses = [
              {
                inherit (host) address;
                prefixLength = 64;
              }
            ];
            networking.firewall.filterForward = true;
          })
          hosts)
        {
          # Two applications, an MCP server, and the stand-in provider, which
          # runs outside the mesh and answers with the key it received. One
          # application adds a model with a key of its own to the gateway.
          alpha = {
            system.services = {
              chat = {
                imports = [top.self.modules.service.agentgateway idle];
                idr.mesh.id = chatId;
                idr.agentgateway = {
                  id = gatewayId;
                  psk.exec = "printf %s ${meshFixture.psk}";
                  names = [name];
                  tls = [name];
                  llm.models = [
                    (model "own" chatId {
                      exec = "printf %s ${ownKey}";
                      secrets = {};
                    })
                  ];
                };
              };
              other = application otherId;
              tools = {
                imports = [top.self.modules.service.mesh];
                idr.mesh = {
                  id = toolsId;
                  peers.${gatewayId} = {
                    psk = meshFixture.secret "psk";
                    # The gateway calls the MCP server.
                    inbound.http = {
                      proto = "tcp";
                      port = 8000;
                    };
                  };
                };
                process.argv = [(lib.getExe python) "${tools}"];
                systemd.service = {
                  wantedBy = lib.mkOverride 900 [];
                  serviceConfig.DynamicUser = true;
                };
              };
            };
            environment.systemPackages = [python pkgsLinux.openssl];
            networking.firewall.allowedTCPPorts = [443];
            services.nginx = {
              enable = true;
              virtualHosts.${domain} = {
                onlySSL = true;
                listen = [
                  {
                    addr = "[::]";
                    port = 443;
                    ssl = true;
                  }
                ];
                sslCertificate = "${pki}/api.pem";
                sslCertificateKey = "${pki}/api.key";
                locations."/v1/chat/completions".extraConfig = ''
                  default_type application/json;
                  return 200 '{"id":"c1","object":"chat.completion","created":1,"model":"gpt-test","choices":[{"index":0,"message":{"role":"assistant","content":"key=$http_authorization"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2}}';
                '';
              };
            };
          };
          # The gateway's role: its ports, the provider's model with its key,
          # and the MCP server.
          beta = {nodes, ...}: {
            # A collector, which reads the gateway's statistics.
            imports = [
              (lib.modules.importApply ../../telemetry/checks/collector.nix {
                inherit top;
                meshId = "7e1e00000001";
              })
            ];
            idr.network.physical.enable = true;
            system.services.gateway = {config, ...}: {
              imports = [nodes.alpha.system.services.chat.idr.agentgateway.module ./alert-tests.nix];
              idr.mesh.tls.caSecret = meshFixture.secret "gateway-ca";
              idr.network.dns.upstream = "physical";
              idr.network.links.physical.routes = top.idr-lib.uplinkRoutes {
                https = {
                  proto = "tcp";
                  port = 443;
                  destinations = [hosts.alpha.address];
                };
              };
              idr.mesh = {
                id = gatewayId;
                peers = let
                  tcp = port: {
                    proto = "tcp";
                    inherit port;
                  };
                in {
                  # An application without the contract, on the LLM gateway
                  # only.
                  ${otherId} = {
                    psk = meshFixture.secret "psk";
                    inbound.http = tcp 80;
                  };
                  ${toolsId}.psk = meshFixture.secret "psk";
                  # chat stands in for the users of the UI and for a scraper
                  # of the statistics; its module opens the gateways it uses.
                  ${chatId}.inbound = {
                    http = tcp 8081;
                    metrics = tcp 15020;
                  };
                };
              };
              idr.agentgateway-server = {
                gateways = {
                  llm.port = 80;
                  mcp.port = 8080;
                  ui.port = 8081;
                  sso.port = 8083;
                  # For applications that call the gateway over HTTPS, with
                  # the certificate that the mesh issues for their names.
                  secure = {
                    port = 443;
                    protocol = "HTTPS";
                    tls = {inherit (config.idr.mesh.tls.certificates.agentgateway) cert key;};
                  };
                };
                llm = {
                  gateways = ["llm" "secure"];
                  models = [(model "chat" chatId shared)];
                };
                mcp = {
                  gateways = ["mcp"];
                  targets = [
                    {
                      name = "tools";
                      mcp.host = "http://${toolsId}.mesh:8000/mcp";
                    }
                  ];
                };
                # A route for those who sign in at an identity provider,
                # whose endpoints and keys are given, so that nothing is
                # fetched; its cookies need the key from the environment.
                oidcCookieSecret = meshFixture.secret "oidc-cookie";
                routes = [
                  {
                    name = "sso";
                    gateways = ["sso"];
                    policies.oidc = {
                      issuer = "https://id.example.test";
                      authorizationEndpoint = "https://id.example.test/auth";
                      tokenEndpoint = "https://id.example.test/token";
                      jwks = builtins.toJSON {keys = [];};
                      clientId = "gateway";
                      clientSecret = meshFixture.secret "oidc-client";
                      redirectURI = "http://${gatewayId}.mesh:8083/oauth/callback";
                    };
                    backends = [{host = "127.0.0.1:9";}];
                  }
                ];
                # The UI, for those who have its password.
                htpasswd.ui.users.admin = meshFixture.secret "ui-admin";
                ui = {
                  gateways = ["ui"];
                  policies.basicAuth = {
                    mode = "strict";
                    htpasswd.file = config.idr.agentgateway-server.htpasswd.ui.file;
                  };
                };
              };
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            # The provider's address is fixed in the model; these resolve nothing.
            idr.network.dns.nameservers = [hosts.alpha.address];
            systemd.tmpfiles.rules = [
              "C /run/mesh-test-secrets/gateway-ca 0400 root root - ${pkgsLinux.writeText "gateway-ca" "public-test-gateway-ca"}"
              "C /run/mesh-test-secrets/provider-key 0400 root root - ${pkgsLinux.writeText "provider-key" providerKey}"
              "C /run/mesh-test-secrets/not-a-certificate 0400 root root - ${pkgsLinux.writeText "not-a-certificate" "none"}"
              "C /run/mesh-test-secrets/ui-admin 0400 root root - ${pkgsLinux.writeText "ui-admin" uiHash}"
              "C /run/mesh-test-secrets/oidc-cookie 0400 root root - ${pkgsLinux.writeText "oidc-cookie" (lib.concatStrings (lib.genList (_: "ab") 32))}"
              "C /run/mesh-test-secrets/oidc-client 0400 root root - ${pkgsLinux.writeText "oidc-client" "public-test-oidc-client"}"
            ];
            # Deployments: one adds a model, one names a certificate that is
            # none, one changes a startup setting, one does so with an
            # address that cannot serve the statistics, and one also has
            # agentgateway run without a thread per core.
            specialisation = let
              gateway = configuration: {configuration.system.services.gateway.idr.agentgateway-server = configuration;};
            in {
              added = gateway {
                llm.models = [
                  # Its key is a text of the configuration, not a file.
                  (let
                    other = model "other" otherId shared;
                  in
                    other // {params = other.params // {apiKey = shared;};})
                ];
              };
              broken = gateway {
                gateways.tls = {
                  port = 8443;
                  protocol = "HTTPS";
                  tls = {
                    cert = meshFixture.secret "not-a-certificate";
                    key = meshFixture.secret "not-a-certificate";
                  };
                };
              };
              startup = gateway {config.sensitiveHeaders = ["x-test"];};
              # A startup setting, and statistics at a port that a gateway has.
              colliding = gateway {
                config.sensitiveHeaders = ["x-collide"];
                config.statsAddr = "[::]:80";
              };
              single = gateway {
                config.sensitiveHeaders = ["x-test"];
                threadPerCore = false;
              };
            };
          };
        }
      ];

      testScript = assert promql.tested "gateway" config.nodes.beta.system.services.gateway {inherit (collected.alerts) idr-agentgateway-traffic;}; ''
        ${meshFixture.script}

        def chat(service, model):
            body = '{"model":"' + model + '","messages":[{"role":"user","content":"hi"}]}'
            return inside(
                "curl --noproxy '*' --silent --show-error --connect-timeout 2 --max-time 6"
                + " --header 'content-type: application/json'"
                + f" --data '{body}' http://${name}/v1/chat/completions",
                service,
            )

        def deploy(specialisation):
            return f"/run/booted-system/specialisation/{specialisation}/bin/switch-to-configuration test"

        def invocation():
            return beta.succeed("systemctl show gateway.service --property=InvocationID,MainPID").strip()

        # Serving processes, without one that validates for a reload.
        def processes():
            return set(beta.succeed("pgrep -x agentgateway -a | grep -v -- --validate-only | cut -d' ' -f1 || true").split())

        # What tells the settings of the process that serves.
        def settings():
            return beta.succeed("cat /run/idr-agentgateway-gateway/current")

        # Requests while the gateway changes; each failure as curl's exit code,
        # the time and what curl tells. Five failures end it early.
        # The application's process is looked up once; each iteration leaves
        # its time in a file of its own. The driver runs commands with
        # errexit, which would end the probe at its first failed request.
        def start_probe(name):
            request = chat("chat", "gpt-chat").replace('"$(systemctl show chat.service --property=MainPID --value)"', "$pid")
            alpha.succeed(
                f"rm -f /tmp/{name} /tmp/{name}.beat; (set +eu +o pipefail; pid=$(systemctl show chat.service --property=MainPID --value); failures=0; for _ in $(seq 150); do "
                + f"date +%T.%N >> /tmp/{name}.beat; "
                + "out=$(timeout 10 " + request + " 2>&1); code=$?; "
                + "case $out in *key=Bearer*) ;; *) echo \"failed $code $(date +%T.%N) $out\"; failures=$((failures + 1));; esac; "
                + "[ $failures -ge 5 ] && break; sleep 0.1; "
                + f"done > /tmp/{name}; echo finished >> /tmp/{name})"
                + " > /dev/null 2>&1 &"
            )

        # No gap: no connection is refused or times out, and none is answered
        # with an error. A process that stops closes a connection that it
        # accepted just before, with the request unread, so at most one
        # request of each hand-over is reset (curl's 56) or gets no answer (52).
        def finish_probe(name, handovers=1):
            try:
                alpha.wait_until_succeeds(f"grep -q finished /tmp/{name}", timeout=180)
            except Exception:
                # Where the probe stands.
                print(alpha.execute(f"tail -n 3 /tmp/{name}.beat; cat /tmp/{name}; ps -eo pid,ppid,stat,etime,args | grep -E 'curl|nsenter|timeout|systemctl|sleep|date' | grep -v grep")[1])
                raise
            lines = alpha.succeed(f"cat /tmp/{name}").strip().splitlines()
            assert lines[-1] == "finished", (name, lines)
            failures = lines[:-1]
            assert len(failures) <= handovers and all(failure.split()[1] in ["52", "56"] for failure in failures), (name, failures)

        setup_mesh()
        alpha.succeed("systemctl start --no-block chat.service other.service tools.service")
        beta.succeed("systemctl start gateway.service")
        for service in ["chat", "other", "tools"]:
            alpha.wait_for_unit(f"{service}.service", timeout=120)
            wait_registered(alpha, service)
        wait_registered(beta, "gateway")
        alpha.wait_for_unit("nginx.service")

        with subtest("an application's request reaches the provider with the provider's key"):
            reply = alpha.wait_until_succeeds(chat("chat", "gpt-chat") + " | grep 'key='", timeout=90)
            assert "key=Bearer ${providerKey}" in reply, reply

        with subtest("another application is refused the model"):
            alpha.wait_until_succeeds(chat("other", "gpt-chat") + " | grep model_authorization_denied", timeout=90)

        with subtest("an application's own model and key reach the provider through the gateway, for it alone"):
            reply = alpha.succeed(chat("chat", "gpt-own"))
            assert "key=Bearer ${ownKey}" in reply, reply
            reply = alpha.succeed(chat("other", "gpt-own"))
            assert "model_authorization_denied" in reply, reply

        with subtest("an application reaches the gateway over HTTPS, with a certificate that the mesh issues and renews"):
            secure = chat("chat", "gpt-chat").replace("http://${name}/", "https://${name}/")
            reply = alpha.wait_until_succeeds(secure + " | grep 'key='", timeout=90)
            assert "key=Bearer ${providerKey}" in reply, reply
            served = inside(
                "sh -c 'openssl s_client -connect ${name}:443 -servername ${name} < /dev/null 2> /dev/null | openssl x509 -noout -serial'",
                "chat",
            )
            first = alpha.succeed(served).strip()
            running = processes()
            beta.succeed(
                f"rm /var/lib/idr-mesh-ca/tls/gateway/{mesh_prefix.replace(':', '-')}-${gatewayId}/leaves/agentgateway.json",
                "systemctl start idr-mesh-tls@gateway.service",
            )
            alpha.wait_until_succeeds(served + f" | grep -vF '{first}'", timeout=60)
            alpha.succeed(secure + " | grep 'key='")
            assert processes() == running

        with subtest("an application calls a tool of the MCP server through the gateway"):
            reply = alpha.wait_until_succeeds(inside("${lib.getExe python} ${client} http://${name}:8080/mcp", "chat"), timeout=90)
            assert reply.strip().endswith("\n5"), reply

        with subtest("the statistics are served on the mesh"):
            reply = alpha.succeed(inside("curl --noproxy '*' --silent --show-error --max-time 5 http://${gatewayId}.mesh:15020/metrics", "chat"))
            assert "agentgateway_build_info" in reply, reply[:400]

        with subtest("the collector on the gateway's machine reads the statistics from its own namespace"):
            beta.wait_for_unit("telemetry-collector.service")
            reply = beta.wait_until_succeeds(
                inside("curl --noproxy '*' --fail --silent --show-error --max-time 5 http://${statistics.address}${statistics.path}", "telemetry-collector"),
                timeout=30,
            )
            assert "agentgateway_build_info" in reply, reply[:400]
            # The applications' requests from before, with the labels that the
            # alerts select.
            requests = [line for line in reply.splitlines() if line.startswith("agentgateway_requests_total{")]
            assert any(all(label in line for label in ['route="', 'backend="', 'status="200"', 'reason="Upstream"']) for line in requests), requests

        with subtest("the UI answers a peer it is open to with its password, and cannot change the configuration"):
            ui = "curl --noproxy '*' --silent --show-error --max-time 5 --output /dev/null --write-out '%{http_code}' "
            # The firewall refuses a peer that the UI's port is not open to.
            refused, _ = alpha.execute(inside(ui + "http://${gatewayId}.mesh:8081/ui/", "other"))
            assert refused == 7, refused
            assert alpha.succeed(inside(ui + "http://${gatewayId}.mesh:8081/ui/", "chat")).strip() == "401"
            assert alpha.succeed(inside(ui + "--user admin:wrong http://${gatewayId}.mesh:8081/api/config", "chat")).strip() == "401"
            assert alpha.succeed(inside(ui + "--user admin:public-test-ui http://${gatewayId}.mesh:8081/ui/", "chat")).strip() == "200"
            written = ui + "--user admin:public-test-ui --request POST --header 'content-type: application/json' --data '{}' "
            assert alpha.succeed(inside(written + "http://${gatewayId}.mesh:8081/api/config", "chat")).strip() == "403"

        with subtest("a route with OIDC sends a caller without a session to the identity provider"):
            # The application reaches the route's gateway, which its module
            # opens, and agentgateway has the key of the cookies.
            location = alpha.succeed(inside("curl --noproxy '*' --silent --show-error --max-time 5 --output /dev/null --write-out '%{http_code} %{redirect_url}' http://${gatewayId}.mesh:8083/", "chat")).strip()
            assert location.startswith("302 https://id.example.test/auth?") and "client_id=gateway" in location, location

        before = invocation()
        serving = processes()
        assert len(serving) == 1, serving

        with subtest("a deployment of a model applies to the running agentgateway"):
            beta.succeed(deploy("added"), timeout=180)
            reply = alpha.succeed(chat("other", "gpt-other"))
            assert "key=Bearer ${providerKey}" in reply, reply
            assert invocation() == before
            assert processes() == serving

        with subtest("a rotated key applies to the running agentgateway, as a file and as a text of the configuration"):
            beta.succeed("printf %s ${rotatedKey} > /run/mesh-test-secrets/provider-key", "systemctl reload gateway.service")
            alpha.wait_until_succeeds(chat("chat", "gpt-chat") + " | grep 'key=Bearer ${rotatedKey}'", timeout=30)
            alpha.wait_until_succeeds(chat("other", "gpt-other") + " | grep 'key=Bearer ${rotatedKey}'", timeout=30)
            assert invocation() == before
            assert processes() == serving

        with subtest("a deployment that agentgateway refuses on the machine fails, and the previous configuration serves"):
            beta.fail(deploy("broken"))
            reply = alpha.succeed(chat("chat", "gpt-chat"))
            assert "key=Bearer ${rotatedKey}" in reply, reply
            assert invocation() == before
            assert processes() == serving

        with subtest("a deployment whose new agentgateway cannot serve its statistics fails, and one of the previous settings serves, without a gap"):
            previous = settings()
            start_probe("rollback")
            beta.fail(deploy("colliding"))
            finish_probe("rollback", handovers=2)
            beta.wait_until_succeeds("test $(pgrep -x agentgateway | wc -l) = 1", timeout=60)
            assert settings() == previous, (previous, settings())
            reply = alpha.succeed(chat("chat", "gpt-chat"))
            assert "key=Bearer ${rotatedKey}" in reply, reply
            reply = alpha.succeed(inside("curl --noproxy '*' --silent --show-error --max-time 5 http://${gatewayId}.mesh:15020/metrics", "chat"))
            assert "agentgateway_config_synchronized 1" in reply, reply[:400]
            assert invocation() == before
            # Another process, of the settings from before.
            assert processes().isdisjoint(serving), (serving, processes())
            serving = processes()

        with subtest("a changed startup setting starts a new agentgateway beside the serving one, without a gap, and an open call ends on the old one"):
            call = inside("${lib.getExe python} ${client} http://${name}:8080/mcp hold", "chat")
            alpha.succeed(f"({call}) > /tmp/held 2>&1 &")
            alpha.wait_until_succeeds("journalctl -u tools.service -o cat | grep -x holding", timeout=30)
            start_probe("probe")
            beta.succeed(deploy("startup"), timeout=180)
            assert len(processes()) == 2, processes()
            alpha.succeed("touch /run/release-hold")
            alpha.wait_until_succeeds("grep -x released /tmp/held", timeout=15)
            finish_probe("probe")
            beta.wait_until_succeeds("test $(pgrep -x agentgateway | wc -l) = 1", timeout=60)
            replaced = processes()
            assert replaced.isdisjoint(serving), (serving, replaced)
            assert invocation() == before
            reply = alpha.succeed(inside("curl --noproxy '*' --silent --show-error --max-time 5 http://${gatewayId}.mesh:15020/metrics", "chat"))
            assert "agentgateway_build_info" in reply, reply[:400]

        with subtest("without a thread per core, the serving agentgateway exits before the new one starts, once its closed connections release the ports"):
            # A client keeps a connection open that the serving process closes
            # as it exits. The kernel keeps the server's side, which takes the
            # port from a process of the other kind, here for five seconds.
            namespace = "--net=/run/idr-mesh-netns/gateway/namespace"
            beta.succeed(f"nsenter {namespace} sysctl --quiet --write net.ipv4.tcp_fin_timeout=5")
            held = "exec 3<>/dev/tcp/${name}/80; printf 'GET / HTTP/1.1\\r\\nHost: ${name}\\r\\n\\r\\n' >&3; sleep 600"
            alpha.succeed("systemd-run --unit=held --property=Environment=PATH=/run/current-system/sw/bin " + inside("bash -c " + json.dumps(held), "chat"))
            beta.wait_until_succeeds(f"nsenter {namespace} ss -Htan state established '( sport = :80 )' | grep -q .", timeout=30)
            beta.succeed(deploy("single"), timeout=180)
            beta.succeed("journalctl -u gateway.service | grep -q 'release its ports'")
            alpha.succeed("systemctl stop held.service")
            alpha.wait_until_succeeds(chat("chat", "gpt-chat") + " | grep 'key=Bearer ${rotatedKey}'", timeout=60)
            single = processes()
            assert len(single) == 1 and single.isdisjoint(replaced), (replaced, single)
            assert invocation() == before

        with subtest("with a thread per core again, the serving agentgateway, which shares no ports, exits first once more"):
            beta.succeed(deploy("startup"), timeout=180)
            alpha.wait_until_succeeds(chat("chat", "gpt-chat") + " | grep 'key=Bearer ${rotatedKey}'", timeout=60)
            again = processes()
            assert len(again) == 1 and again.isdisjoint(single), (single, again)
            assert invocation() == before
            # From here on, a new one starts beside it.
            start_probe("beside")
            beta.succeed(deploy("added"), timeout=180)
            finish_probe("beside")
            beta.wait_until_succeeds("test $(pgrep -x agentgateway | wc -l) = 1", timeout=60)
            assert processes().isdisjoint(again)

        with subtest("a stop ends every process, which systemd has none left to kill"):
            began = beta.succeed("date '+%Y-%m-%d %H:%M:%S'").strip()
            beta.succeed("systemctl stop gateway.service")
            assert processes() == set()
            assert beta.succeed("systemctl show gateway.service --property=Result --value").strip() == "success"
            beta.fail(f"journalctl --sync; journalctl --unit gateway.service --since '{began}' | grep SIGKILL")

        with subtest("a start without a secret fails and tells why, and the next one serves"):
            beta.succeed("mv /run/mesh-test-secrets/provider-key /run/mesh-test-secrets/provider-key.away")
            beta.fail("systemctl start gateway.service")
            assert processes() == set()
            beta.succeed("journalctl --sync; journalctl --unit gateway.service --boot | tail -n 40 | grep /run/mesh-test-secrets/provider-key")
            beta.succeed("mv /run/mesh-test-secrets/provider-key.away /run/mesh-test-secrets/provider-key", "systemctl start gateway.service")
            alpha.wait_until_succeeds(chat("chat", "gpt-chat") + " | grep 'key=Bearer ${rotatedKey}'", timeout=90)
      '';
    });

    # Two instances of a gateway, one on each machine, for one application
    # that calls them over HTTPS. Each answers a route of the application's.
    checks.agentgateway-replicas = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      gateway = module: {config, ...}: {
        imports = [module];
        idr.mesh = {
          id = gatewayId;
          tls.caSecret = meshFixture.secret "gateway-ca";
        };
        idr.agentgateway-server.gateways = {
          llm.port = 80;
          secure = {
            port = 443;
            protocol = "HTTPS";
            tls = {inherit (config.idr.mesh.tls.certificates.agentgateway) cert key;};
          };
        };
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
      authority = "C /run/mesh-test-secrets/gateway-ca 0400 root root - ${pkgsLinux.writeText "gateway-ca" "public-test-gateway-ca"}";
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "agentgateway-replicas";

      nodes = {
        alpha = {config, ...}: {
          system.services = {
            chat = {
              imports = [top.self.modules.service.agentgateway idle];
              idr.mesh.id = chatId;
              idr.agentgateway = {
                id = gatewayId;
                psk.exec = "printf %s ${meshFixture.psk}";
                names = [name];
                tls = [name];
                routes = [
                  {
                    name = "hello";
                    gateways = ["llm" "secure"];
                    policies.directResponse = {
                      body = "hello";
                      status = 200;
                    };
                  }
                ];
              };
            };
            gateway = gateway config.system.services.chat.idr.agentgateway.module;
          };
          systemd.tmpfiles.rules = [authority];
        };
        beta = {nodes, ...}: {
          system.services.gateway = gateway nodes.alpha.system.services.chat.idr.agentgateway.module;
          systemd.tmpfiles.rules = [authority];
        };
      };

      testScript = ''
        ${meshFixture.script}

        def hello(address, secure):
            url = "https://${name}/" if secure else "http://${name}/"
            return inside(
                "curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 "
                + f"--resolve '${name}:{443 if secure else 80}:[{address}]' {url}",
                "chat",
            )

        # The addresses that the application resolves the gateway's name to.
        def addresses():
            return sorted(set(alpha.succeed(inside("getent ahostsv6 ${name}", "chat") + " | cut -d' ' -f1").split()))

        setup_mesh()
        alpha.succeed("systemctl start --no-block chat.service gateway.service")
        beta.succeed("systemctl start --no-block gateway.service")
        for machine in [alpha, beta]:
            machine.wait_for_unit("gateway.service", timeout=180)
            wait_registered(machine, "gateway")
        alpha.wait_for_unit("chat.service", timeout=120)
        wait_registered(alpha, "chat")

        with subtest("each instance serves the application, over HTTPS with a certificate that it trusts"):
            alpha.wait_until_succeeds(inside("getent ahostsv6 ${name}", "chat") + " | cut -d' ' -f1 | sort -u | wc -l | grep -x 2", timeout=90)
            both = addresses()
            for address in both:
                for secure in [False, True]:
                    reply = alpha.wait_until_succeeds(hello(address, secure), timeout=90)
                    assert reply.strip() == "hello", (address, secure, reply)

        with subtest("the application is served while one instance is stopped, and by both once it is back"):
            beta.succeed("systemctl stop gateway.service")
            secure = inside("curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 https://${name}/", "chat")
            alpha.wait_until_succeeds(secure + " | grep -x hello", timeout=90)
            beta.succeed("systemctl start gateway.service")
            wait_registered(beta, "gateway")
            alpha.wait_until_succeeds(inside("getent ahostsv6 ${name}", "chat") + " | cut -d' ' -f1 | sort -u | wc -l | grep -x 2", timeout=90)
            for address in addresses():
                reply = alpha.wait_until_succeeds(hello(address, True), timeout=90)
                assert reply.strip() == "hello", (address, reply)
      '';
    });

    # The gateway on a public domain, as the README shows it: an application
    # of an Envoy ingress, which forwards to a gateway with an API key for each
    # caller. The ingress serves plain HTTP here; its HTTPS has a check of its
    # own.
    checks.agentgateway-ingress = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      ingressId = "555555555555";
      publicDomain = "llm.example.com";
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "agentgateway-ingress";

      nodes = lib.mkMerge [
        (lib.mapAttrs (_: host: {
            networking.interfaces.eth1.ipv6.addresses = [
              {
                inherit (host) address;
                prefixLength = 64;
              }
            ];
            networking.firewall.filterForward = true;
          })
          hosts)
        {
          # The ingress role, with the module of the gateway's service.
          alpha = {nodes, ...}: {
            system.services.ingress = {config, ...}: {
              imports = [top.self.modules.service.envoy nodes.beta.system.services.gateway.idr.envoy.gateways.public.module];
              idr.mesh.id = ingressId;
              idr.network.links.physical.publish.http = {
                proto = "tcp";
                port = config.idr.envoy.httpRedirect.port;
                sources = [hosts.beta.address];
              };
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
          };
          # The gateway's role: a gateway that requires a caller's key, and
          # what the ingress forwards there.
          beta = {
            system.services.gateway = {config, ...}: {
              imports = [top.self.modules.service.agentgateway-server top.self.modules.service.envoy-gateways];
              idr.mesh = {
                id = gatewayId;
                peers.${config.idr.envoy.gateways.public.id}.inbound.http = {
                  proto = "tcp";
                  port = 8082;
                };
              };
              idr.agentgateway-server = {
                gateways.public = {
                  port = 8082;
                  apiKey = {
                    mode = "strict";
                    keys = [{key = meshFixture.secret "partner-key";}];
                  };
                };
                routes = [
                  {
                    name = "hello";
                    gateways = ["public"];
                    policies.directResponse = {
                      body = "hello";
                      status = 200;
                    };
                  }
                ];
              };
              idr.envoy.gateways.public = let
                name = "${config.idr.mesh.id}-llm";
              in {
                id = ingressId;
                psk.exec = "printf %s ${meshFixture.psk}";
                # The ingress's plain HTTP.
                ingress.routes = "http";
                ingress.envoy.resources = {
                  routes = [
                    {
                      name = config.idr.envoy.gateways.public.ingress.routes;
                      virtual_hosts = [
                        {
                          inherit name;
                          domains = [publicDomain];
                          routes = [
                            {
                              match.prefix = "/";
                              route = {
                                cluster = name;
                                timeout = "0s";
                              };
                            }
                          ];
                        }
                      ];
                    }
                  ];
                  clusters = [
                    {
                      inherit name;
                      type = "STRICT_DNS";
                      dns_lookup_family = "V6_ONLY";
                      load_assignment = {
                        cluster_name = name;
                        endpoints = [
                          {
                            lb_endpoints = [
                              {
                                endpoint.address.socket_address = {
                                  address = "${config.idr.mesh.id}.mesh";
                                  port_value = 8082;
                                };
                              }
                            ];
                          }
                        ];
                      };
                    }
                  ];
                };
              };
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            systemd.tmpfiles.rules = ["C /run/mesh-test-secrets/partner-key 0400 root root - ${pkgsLinux.writeText "partner-key" "public-test-partner-key"}"];
          };
        }
      ];

      testScript = ''
        ${meshFixture.script}

        # A caller outside the mesh, at the ingress's published port.
        def call(key=None):
            header = f"--header 'Authorization: Bearer {key}' " if key else ""
            return beta.succeed(
                "curl --noproxy '*' --silent --show-error --max-time 5 --output /tmp/reply --write-out '%{http_code}' "
                + f"--header 'Host: ${publicDomain}' {header}http://[${hosts.alpha.address}]/; echo; cat /tmp/reply"
            ).split("\n", 1)

        setup_mesh()
        beta.succeed("systemctl start gateway.service")
        alpha.succeed("systemctl start ingress.service")
        wait_registered(beta, "gateway")
        wait_registered(alpha, "ingress")

        with subtest("a caller outside the mesh reaches the gateway through the ingress with its key, and only with it"):
            beta.wait_until_succeeds(
                "curl --noproxy '*' --silent --fail --max-time 5 --header 'Host: ${publicDomain}' "
                + "--header 'Authorization: Bearer public-test-partner-key' http://[${hosts.alpha.address}]/ | grep -x hello",
                timeout=90,
            )
            code, body = call("public-test-partner-key")
            assert code == "200" and body.strip() == "hello", (code, body)
            for key in [None, "wrong"]:
                code, body = call(key)
                assert code == "401", (key, code, body)
      '';
    });
  };
}
