# Two applications share a virtual host on the ingress and a filter chain,
# hostname, route and backend on the egress. Other callers use detection
# and a default policy without route overrides.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.envoy-coraza = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      ingressId = "444444444444";
      egressId = "555555555555";
      backendId = meshFixture.instances.alpha.id;
      psk.exec = "printf %s ${meshFixture.psk}";
      marker = id: ''SecRule REQUEST_HEADERS:X-Policy-Test "@streq marked" "id:${toString id},phase:1,deny,status:403,log"'';
      routeRule = id: value: ''SecRule REQUEST_HEADERS:X-Route-Test "@streq ${value}" "id:${toString id},phase:1,deny,status:409,log"'';
      credentialRule = ''SecRule REQUEST_HEADERS:Authorization "@streq Bearer test-upstream-key" "id:10005,phase:1,deny,status:403,log"'';
      formRule = ''SecRule ARGS_POST:form "@streq check" "id:10011,phase:2,deny,status:403,log"'';
      originalHeader = ''SecRule REQUEST_HEADERS:X-Before-Route "@streq initial" "id:10012,phase:1,deny,status:412,log"'';
      replacement = {
        mode = "block";
        crs = false;
        requestBody = false;
        afterCRS = [(routeRule 10007 "replacement") credentialRule formRule originalHeader];
      };
      table = routes: [
        {
          name = "apps";
          virtual_hosts = [
            {
              name = "shared";
              inherit routes;
            }
          ];
        }
      ];
      namedRoute = name: path: {
        inherit name;
        match.path = path;
        route.cluster = "backend";
      };
      ingressPolicy = {
        mode = "block";
        crs = false;
        afterCRS = [
          (marker 10001)
          formRule
          ''SecRule ARGS:choice "@streq inspect" "id:10002,phase:2,deny,status:403,log"''
          ''SecRule RESPONSE_HEADERS:X-Reply "@streq hold" "id:10003,phase:3,deny,status:403,log"''
        ];
      };
      egressPolicy = {
        mode = "block";
        crs = false;
        responseBody = true;
        afterCRS = [
          (marker 10001)
          ''SecRule RESPONSE_BODY "@contains inspect reply" "id:10004,phase:4,deny,status:403,log"''
          # Matches only if inspection ran after adding the upstream key.
          credentialRule
        ];
      };
      observe = {
        crs = false;
        afterCRS = [(marker 10006)];
      };
      backend = pkgs.pkgsLinux.writeText "coraza-test-backend.py" ''
        import asyncio
        from aiohttp import web

        released = asyncio.Event()

        async def reply(request):
            print("received", request.path, request.headers.get("X-Trace", ""), flush=True)
            if "events" in request.query:
                response = web.StreamResponse(headers={"Content-Type": "text/event-stream"})
                await response.prepare(request)
                await response.write(b"data: first\n\n")
                await asyncio.wait_for(released.wait(), timeout=60)
                await response.write(b"data: second\n\n")
                return response
            if "release" in request.query:
                released.set()
            if "count" in request.query:
                size = 0
                async for chunk in request.content.iter_chunked(65536):
                    size += len(chunk)
                body = str(size)
            elif request.path == "/upstream-key" or "upstream-key" in request.query:
                body = request.headers.get("Authorization", "")
            else:
                body = request.headers.get("X-Reply", "backend")
            return web.Response(text=body, headers={"X-Reply": request.headers.get("X-Reply", "normal")})

        app = web.Application()
        app.router.add_route("*", "/{path:.*}", reply)
        web.run_app(app, host="::", port=8080)
      '';
      # Two requests on one connection, the second once told to.
      kept = pkgs.pkgsLinux.writeText "coraza-kept-connection.py" ''
        import http.client
        import time
        from pathlib import Path

        connection = http.client.HTTPConnection("api.example.test", 8080, timeout=20)

        def ask(headers):
            connection.request("GET", "/api", headers=headers)
            response = connection.getresponse()
            response.read()
            print(response.status, flush=True)

        ask({})
        connection.auto_open = 0
        while not Path("/run/coraza-ask-again").exists():
            time.sleep(0.1)
        ask({"X-Policy-Test": "marked"})
      '';
      client = name: ingress: egress: {
        imports = [top.self.modules.service.envoy-gateways];
        idr.envoy.gateways.public = {
          inherit psk;
          id = ingressId;
          ingress.coraza = ingress;
          ingress.routes = "apps";
          ingress.envoy.resources.routes = table [
            {
              match.path = "/${name}";
              route.cluster = "backend";
            }
          ];
        };
        idr.envoy.gateways.outbound = {
          inherit psk;
          id = egressId;
          egress.coraza = egress;
          egress.domains = ["api.example.test"];
          egress.envoy.resources.listeners = [
            {
              name = "http";
              filter_chains = [{name = "shared";}];
            }
          ];
        };
      };
      gateway = id: extraFilters: {
        idr.mesh.id = id;
        idr.envoy.httpRedirect.enable = false;
        idr.envoy.resources = {
          listeners = let
            http = {
              name = "http";
              address.socket_address = {
                address = "::";
                port_value = 8080;
              };
              filter_chains = [
                {
                  name = "shared";
                  filters = [
                    {
                      name = "envoy.filters.network.http_connection_manager";
                      typed_config =
                        typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
                        // {
                          stat_prefix = "apps";
                          rds.route_config_name = "apps";
                          http_filters =
                            extraFilters
                            ++ [
                              {
                                name = "envoy.filters.http.router";
                                typed_config = typed "filters.http.router.v3.Router";
                              }
                            ];
                        };
                    }
                  ];
                }
              ];
            };
          in
            [http]
            ++ lib.optional (id == ingressId) (http
              // {
                name = "small";
                address.socket_address = {
                  address = "::";
                  port_value = 8081;
                };
                per_connection_buffer_limit_bytes = 32768;
              })
            ++ lib.optional (id == egressId) (http
              // {
                name = "route-only";
                address.socket_address = {
                  address = "::";
                  port_value = 8082;
                };
              });
          routes = [
            {
              name = "apps";
              virtual_hosts = [
                {
                  name = "shared";
                  domains = ["*"];
                }
              ];
            }
          ];
          clusters = [
            {
              name = "backend";
              type = "STRICT_DNS";
              dns_lookup_family = "V6_ONLY";
              load_assignment = {
                cluster_name = "backend";
                endpoints = [
                  {
                    lb_endpoints = [
                      {
                        endpoint.address.socket_address = {
                          address = "${backendId}.mesh";
                          port_value = 8080;
                        };
                      }
                    ];
                  }
                ];
              };
            }
          ];
        };
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
      upstreamKey = {
        name = "envoy.filters.http.credential_injector";
        typed_config =
          typed "filters.http.credential_injector.v3.CredentialInjector"
          // {
            credential = {
              name = "envoy.http.injected_credentials.generic";
              typed_config = typed "http.injected_credentials.generic.v3.Generic" // {credential.name = "upstream-key";};
            };
          };
      };
      secretFormatter = name: [
        {
          name = "envoy.formatter.generic_secret";
          typed_config = typed "formatter.generic_secret.v3.GenericSecret" // {secret_configs.${name}.name = name;};
        }
      ];
      headerMutation = name: mutations: {
        inherit name;
        typed_config = typed "filters.http.header_mutation.v3.HeaderMutation" // {inherit mutations;};
      };
      stripMarker = headerMutation "remove-client-marker" {
        request_mutations = [{remove = "x-before-route";}];
        # This formatter is used on responses only.
        response_mutations = [
          {
            append.header = {
              key = "x-fixture-label";
              value = "%SECRET(response-label)%";
            };
          }
        ];
        formatters = secretFormatter "response-label";
      };
      formattedKey = headerMutation "format-upstream-credential" {
        request_mutations = [
          {
            append = {
              header = {
                key = "authorization";
                value = "%SECRET(upstream-key)%";
              };
              append_action = "OVERWRITE_IF_EXISTS";
            };
          }
        ];
        formatters = secretFormatter "upstream-key";
      };
      idle = {
        process.argv = [(lib.getExe' pkgs.pkgsLinux.coreutils "sleep") "infinity"];
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "envoy-coraza";

      nodes.alpha = {
        config,
        nodes,
        ...
      }: {
        system.services = {
          app = {
            imports = [(client "first" ingressPolicy null)];
            process.argv = lib.mkForce [(lib.getExe (pkgs.pkgsLinux.python3.withPackages (ps: [ps.aiohttp]))) backend];
            idr.envoy.gateways.public.ingress = {
              envoy.resources.routes = table (map (name: namedRoute name "/first/${name}") ["inherit" "replace" "off" "required"]);
              corazaRoutes = {
                replace = replacement;
                off = null;
                required = null;
              };
            };
            idr.envoy.gateways.outbound.egress = {
              listeners = ["http" "route-only"];
              corazaRoutes.shared = replacement;
              envoy.resources.listeners = [
                {
                  name = "route-only";
                  filter_chains = [{name = "shared";}];
                }
              ];
            };
          };
          observer = {
            imports = [(client "observed" observe observe) idle];
            idr.mesh.id = "777777777777";
            idr.envoy.gateways.outbound.egress.corazaRoutes.shared = null;
          };
          legacy = {
            imports = [
              (client "legacy" null {
                mode = "block";
                crs = false;
                afterCRS = [originalHeader];
              })
              idle
            ];
            idr.mesh.id = "888888888888";
          };
          ingress = {
            imports = [
              (gateway ingressId [(headerMutation "strip-word" {request_mutations = [{remove = "x-word";}];})])
              config.system.services.app.idr.envoy.gateways.public.module
              nodes.beta.system.services.app.idr.envoy.gateways.public.module
              config.system.services.observer.idr.envoy.gateways.public.module
              config.system.services.legacy.idr.envoy.gateways.public.module
            ];
            idr.envoy = {
              # The /bundle rule must still see X-Word.
              coraza.ingressBefore = ["strip-word"];
              # A limit of its own, with each action above it.
              coraza.routes.apps.shared.limited = {
                mode = "block";
                crs = false;
                requestBodyLimit = 128;
                afterCRS = [formRule];
              };
              coraza.routes.apps.shared.prefix = {
                mode = "block";
                crs = false;
                requestBodyLimit = 128;
                requestBodyLimitAction = "ProcessPartial";
                afterCRS = [formRule];
              };
              # Rules and their data as files.
              coraza.routes.apps.shared.bundle = {
                mode = "block";
                crs = false;
                files = {
                  "rules/main.conf" = pkgs.writeText "coraza-main.conf" ''
                    SecRule REQUEST_HEADERS:X-Word "@pmFromFile words.txt" "id:10030,phase:1,deny,status:409"
                  '';
                  "rules/words.txt" = pkgs.writeText "waf-words" "review-marker";
                };
                afterCRS = ["Include rules/main.conf"];
              };
              coraza.routes.apps.shared.crs.mode = "block";
              # Independent gateway protection still applies on a route where
              # its application explicitly opts out.
              coraza.routes.apps.shared.required = {
                mode = "block";
                crs = false;
                afterCRS = [(routeRule 10008 "gateway")];
              };
              resources.routes = table [(namedRoute "crs" "/crs") (namedRoute "limited" "/limited") (namedRoute "prefix" "/prefix") (namedRoute "bundle" "/bundle")];
            };
          };
        };
      };
      nodes.beta = {
        config,
        nodes,
        ...
      }: {
        specialisation.port.configuration.system.services.egress.idr.coraza.port = 1022;
        system.services = {
          app = {
            imports = [(client "second" null egressPolicy)];
            idr.envoy.gateways.public.ingress = {
              envoy.resources.routes = table [(namedRoute "replace" "/second/replace")];
              corazaRoutes.replace = {
                mode = "block";
                crs = false;
                afterCRS = [(routeRule 10009 "second")];
              };
            };
            # Omitted policy fields use their defaults. In particular this
            # route detects, although this caller's fallback blocks.
            idr.envoy.gateways.outbound.egress.corazaRoutes.shared = {
              crs = false;
              afterCRS = [(routeRule 10010 "replacement")];
            };
          };
          egress = {
            imports = [
              (gateway egressId [stripMarker formattedKey upstreamKey])
              nodes.alpha.system.services.app.idr.envoy.gateways.outbound.module
              config.system.services.app.idr.envoy.gateways.outbound.module
              nodes.alpha.system.services.observer.idr.envoy.gateways.outbound.module
              nodes.alpha.system.services.legacy.idr.envoy.gateways.outbound.module
            ];
            idr.envoy.resources = {
              secrets = [
                {
                  name = "upstream-key";
                  generic_secret.secret.inline_string = "Bearer test-upstream-key";
                }
                {
                  name = "response-label";
                  generic_secret.secret.inline_string = "public-fixture-label";
                }
              ];
              routes = table [
                (lib.recursiveUpdate (namedRoute "shared" "/shared") {route.upgrade_configs = [{upgrade_type = "websocket";}];})
                (namedRoute "inherit" "/inherit")
                {
                  match.prefix = "/";
                  route.cluster = "backend";
                }
              ];
            };
          };
        };
      };

      testScript =
        meshFixture.script
        + ''
          import shlex

          setup_mesh()
          alpha.succeed("systemctl start observer.service legacy.service ingress.service")
          beta.succeed("systemctl start egress.service")
          for machine, name in [(alpha, "observer"), (alpha, "legacy"), (alpha, "ingress"), (beta, "egress")]:
              wait_registered(machine, name)

          first = (alpha, "app", "api.example.test:8080")
          second = (beta, "app", "api.example.test:8080")
          observer = (alpha, "observer", "api.example.test:8080")
          legacy = (alpha, "legacy", "api.example.test:8080")
          incoming = (alpha, "ingress", "[::1]:8080")
          small = (alpha, "ingress", "[::1]:8081")

          def gateway_request(target, path, *options):
              machine, service, address = target
              args = ["/run/current-system/sw/bin/curl", "--noproxy", "*", "-sS", "--connect-timeout", "2", "--max-time", "6",
                      "--write-out", " %{http_code}", *options, f"http://{address}{path}"]
              return inside(shlex.join(args), service)

          def check(target, path, expected, *options):
              response = target[0].succeed(gateway_request(target, path, *options))
              body, code = response.rsplit(" ", 1)
              assert code.strip() == str(expected), (target[1:], path, response)
              return body

          def processor_calls(machine, gateway):
              line = machine.succeed(f"curl -fsS --unix-socket /run/idr-envoy-{gateway}/admin "
                                     + "'http://localhost/stats?filter=upstream_rq_total' "
                                     + "| grep -F 'cluster.idr-coraza.upstream_rq_total:'")
              return int(line.split()[-1])

          for target, path in [(incoming, "/first"), (first, "/api"), (second, "/api"), (observer, "/api"), (legacy, "/api")]:
              target[0].wait_until_succeeds(gateway_request(target, path) + " | grep -Fx 'backend 200'", timeout=90)

          with subtest("the bundled CRS allows normal requests and enforces its HTTP method policy"):
              host = ["-H", "Host: apps.example.test"]
              assert check(incoming, "/crs", 200, *host) == "backend"
              payload = '{"message":"hello"}'
              assert check(incoming, "/crs?count", 200, *host, "--json", payload) == str(len(payload))
              check(incoming, "/crs", 403, *host, "-X", "PROPFIND", "-H", "X-Trace: rejected-by-crs")
              alpha.wait_until_succeeds("journalctl -u ingress-coraza.service -g " + shlex.quote('"rule_id":911100'), timeout=10)
              alpha.fail("journalctl -u app.service -g 'received /crs rejected-by-crs$'")

          with subtest("a policy's own limit refuses a larger body, or inspects its start"):
              padding = "pad=" + "x" * 200
              check(incoming, "/limited", 403, "--data", "form=check")
              check(incoming, "/limited", 413, "--data", padding)
              check(incoming, "/prefix", 403, "--data", "form=check&" + padding)
              assert check(incoming, "/prefix?count", 200, "--data", padding + "&form=check") == str(len(padding + "&form=check"))
              # Formats that a parser finds incomplete at the limit.
              check(incoming, "/prefix", 200, "--json", json.dumps({"pad": padding}))
              check(incoming, "/prefix", 200, "--form", padding)

          with subtest("a policy reads its rules and their data from its files"):
              check(incoming, "/bundle", 200, "-H", "X-Word: plain")
              check(incoming, "/bundle", 409, "-H", "X-Word: review-marker")

          marked = ["-H", "X-Policy-Test: marked"]
          replaced = ["-H", "X-Route-Test: replacement"]
          trace = ["-H", "X-Trace: rejected-by-ingress"]
          with subtest("applications override their own named ingress routes"):
              calls = processor_calls(alpha, "ingress")
              check(incoming, "/first/off", 200, *marked, *replaced)
              assert processor_calls(alpha, "ingress") == calls
              check(incoming, "/first/inherit", 403, *marked)
              assert processor_calls(alpha, "ingress") > calls
              check(incoming, "/first/replace", 200, *marked)
              check(incoming, "/first/replace", 409, *replaced)
              form = ["--data", "form=check"]
              check(incoming, "/first/inherit", 403, *form)
              assert check(incoming, "/first/replace?count", 200, *form) == str(len("form=check"))
              check(incoming, "/second/replace", 200, *replaced)
              check(incoming, "/second/replace", 409, "-H", "X-Route-Test: second")
              check(incoming, "/first/required", 200, *marked)
              check(incoming, "/first/required", 409, "-H", "X-Route-Test: gateway")

          with subtest("ingress policies follow each application's own path on a shared virtual host"):
              check(incoming, "/first", 403, *marked, *trace)
              check(incoming, "/second", 200, *marked, "-H", "X-Trace: allowed-neighbor")
              check(incoming, "/observed", 200, *marked)
              check(incoming, "/first?choice=inspect", 403)
              check(incoming, "/first", 403, "--data", "choice=inspect", *trace)
              check(incoming, "/first", 200, "--data", "choice=allowed")
              check(incoming, "/first", 403, "-H", "X-Reply: hold")
              alpha.wait_until_succeeds("journalctl -u app.service -g 'received /second allowed-neighbor$'", timeout=10)
              alpha.fail("journalctl -u app.service -g rejected-by-ingress")
              alpha.wait_until_succeeds("journalctl -u ingress-coraza.service -g 10006", timeout=10)

          with subtest("blocking admits bodies through the inspection limit and honors lower listener limits"):
              def upload(size):
                  filename = f"/run/coraza-upload-{size}"
                  alpha.succeed(f"head -c {size} /dev/zero > {filename}")
                  return ["-H", "Content-Type: application/octet-stream", "--data-binary", "@" + filename]

              for target, limit in [(incoming, 1024 * 1024), (small, 32 * 1024)]:
                  assert check(target, "/first?count", 200, *upload(limit)) == str(limit)
                  oversize = upload(limit + 1)
                  check(target, "/first", 413, *oversize, *trace)
                  check(target, "/first", 413, "-H", "Transfer-Encoding: chunked", *oversize, *trace)
              assert check(incoming, "/observed?count", 200, *upload(1048577)) == "1048577"
              alpha.fail("journalctl -u app.service -g rejected-by-ingress")

          with subtest("Coraza releases the processor stream while an inspected HTTP response stays open"):
              alpha.succeed("systemd-run --quiet --unit=coraza-events --property=StandardOutput=file:/run/coraza-events "
                            + gateway_request(incoming, "/first?events", "--no-buffer", "--max-time", "45"))
              alpha.wait_until_succeeds("grep -Fx 'data: first' /run/coraza-events", timeout=20)
              stats = ("curl -fsS --unix-socket /run/idr-envoy-ingress/admin "
                       "'http://localhost/stats?filter=upstream_rq_active'")
              alpha.wait_until_succeeds(stats + " | grep -Fx 'cluster.idr-coraza.upstream_rq_active: 0'", timeout=10)
              alpha.succeed(stats + " | grep -Fx 'cluster.backend.upstream_rq_active: 1'")
              check(incoming, "/first?release", 200)
              alpha.wait_until_succeeds("grep -Fx ' 200' /run/coraza-events", timeout=10)
              events = alpha.succeed("cat /run/coraza-events").splitlines()
              assert events == ["data: first", "", "data: second", "", " 200"], events

          with subtest("egress selects the mesh caller before injecting the upstream credential"):
              impersonate = ["-H", "X-Forwarded-For: fdb4:cb46:ef1:3333:3333:3333:0:1"]
              check(first, "/api", 200, *marked, *impersonate)
              check(second, "/api", 403, *marked, "-H", "X-Trace: rejected-by-egress")
              check(observer, "/api", 200, *marked)
              beta.wait_until_succeeds("journalctl -u egress-coraza.service -g 10006", timeout=10)
              alpha.fail("journalctl -u app.service -g rejected-by-egress")
              assert check(first, "/api", 200, "-H", "X-Reply: inspect reply") == "inspect reply"
              check(second, "/api", 403, "-H", "X-Reply: inspect reply")
              assert check(second, "/upstream-key", 200) == "Bearer test-upstream-key"

          with subtest("one named egress route enforces each mesh caller's own override"):
              calls = processor_calls(beta, "egress")
              check(observer, "/shared", 200, *marked, *replaced)
              assert processor_calls(beta, "egress") == calls
              check(first, "/shared", 200, *marked)
              check(first, "/shared", 409, *replaced)
              assert processor_calls(beta, "egress") > calls
              check(second, "/shared", 200, *marked, *replaced)
              beta.wait_until_succeeds("journalctl -u egress-coraza.service -g " + shlex.quote('"rule_id":10010'), timeout=10)
              check(second, "/inherit", 403, *marked)
              check(first, "/inherit", 200, *replaced)
              check(first, "/shared", 409, *replaced, "-H", "Connection: Upgrade", "-H", "Upgrade: websocket",
                    "-H", "Sec-WebSocket-Version: 13", "-H", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==")
              # The second listener serves the same table, but only the caller
              # with a route override uses it. Other routes need no RPC.
              route_only = (alpha, "app", "api.example.test:8082")
              check(route_only, "/shared", 409, *replaced)
              calls = processor_calls(beta, "egress")
              check(route_only, "/inherit", 200, *marked, *replaced)
              assert processor_calls(beta, "egress") == calls

          with subtest("default and named egress policies inspect at their respective filter positions"):
              original = ["-H", "X-Before-Route: initial"]
              check(legacy, "/shared", 412, *original)
              check(first, "/shared", 403, "-H", "Authorization: Bearer test-upstream-key")
              # This caller sees the marker removed and the original client
              # credential. The formatter then replaces it for the upstream.
              assert check(first, "/shared?upstream-key", 200, *original,
                           "-H", "Authorization: client-placeholder") == "Bearer test-upstream-key"

          with subtest("a connection from before a change of the processor's port stays inspected"):
              beta.succeed("systemd-run --quiet --unit=coraza-kept --property=StandardOutput=file:/run/coraza-kept "
                           + inside("${lib.getExe pkgs.pkgsLinux.python3} ${kept}", "app"))
              beta.wait_until_succeeds("grep -Fx 200 /run/coraza-kept", timeout=20)
              beta.succeed("/run/booted-system/specialisation/port/bin/switch-to-configuration test", timeout=120)
              beta.succeed("touch /run/coraza-ask-again")
              beta.wait_until_succeeds("grep -Fx 403 /run/coraza-kept", timeout=20)
              check(second, "/api", 403, *marked)

          with subtest("a processor outage fails closed for blocking and open for detection"):
              beta.succeed("systemctl stop egress-coraza.service")
              denied = beta.succeed(gateway_request(second, "/api", "-H", "X-Trace: processor-down"))
              assert int(denied.rsplit(" ", 1)[1]) in range(500, 600), denied
              check(observer, "/api", 200, *marked)
              check(first, "/api", 200, *marked)
              alpha.fail("journalctl -u app.service -g processor-down")
              beta.succeed("systemctl start egress-coraza.service")
              beta.wait_until_succeeds(gateway_request(second, "/api") + " | grep -Fx 'backend 200'", timeout=60)
              check(second, "/api", 403, *marked)
        '';
    });
  };
}
