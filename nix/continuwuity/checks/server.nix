top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.continuwuity = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      fixtures = import ../../authelia/checks/fixtures.nix {pkgs = pkgs.pkgsLinux;};
      hosts = {
        alpha = {
          matrix = "444444444444";
          gateway = "555555555555";
          ip = "93.184.216.34";
        };
        beta = {
          matrix = "666666666666";
          gateway = "777777777777";
          ip = "93.184.216.35";
        };
      };
      bridge = "888888888888";
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      tlsListener = {
        name = "https";
        address.socket_address = {
          address = "::";
          port_value = 8448;
          ipv4_compat = true;
        };
        filter_chains = [
          {
            name = "wildcard";
            transport_socket = {
              name = "envoy.transport_sockets.tls";
              typed_config =
                typed "transport_sockets.tls.v3.DownstreamTlsContext"
                // {common_tls_context.tls_certificate_sds_secret_configs = [{name = "wildcard";}];};
            };
            filters = [
              {
                name = "envoy.filters.network.http_connection_manager";
                typed_config =
                  typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
                  // {
                    stat_prefix = "https";
                    rds.route_config_name = "https";
                    http_filters = [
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
      server = name: host: {config, ...}: let
        edge = config.system.services.matrix.idr.envoy.gateways.edge;
      in {
        networking.interfaces.eth1.ipv4.addresses = [
          {
            address = host.ip;
            prefixLength = 24;
          }
        ];
        security.pki.certificateFiles = ["${fixtures}/ca.pem"];
        # Only the SRV target has an address. Only the original Matrix
        # hostname matches the certificate served by the gateway.
        services.dnsmasq = {
          enable = true;
          resolveLocalQueries = false;
          settings = {
            listen-address = "::1";
            bind-interfaces = true;
            no-resolv = true;
            no-hosts = true;
            local = "/test/";
            srv-host = lib.mapAttrsToList (n: _: "_matrix-fed._tcp.${n}.example.test,${n}.srv.example.test,8448,10,10") hosts;
            host-record = lib.mapAttrsToList (n: h: "${n}.srv.example.test,${h.ip}") hosts;
          };
        };
        idr.network.dns.nameservers = ["::1"];
        system.services = {
          gateway = {config, ...}: {
            imports = [top.self.modules.service.envoy edge.module];
            idr.mesh.id = host.gateway;
            idr.network.links.physical.publish.federation = {
              proto = "tcp";
              port = 8448;
              sources = top.idr-lib.allNetworks;
            };
            idr.forwardProxy.enable = true;
            idr.secrets.wildcard.exec = "cat ${fixtures}/wildcard.pem";
            idr.envoy = {
              httpRedirect.enable = false;
              resources = {
                listeners = [tlsListener];
                secrets = [
                  {
                    name = "wildcard";
                    tls_certificate = {
                      certificate_chain = config.idr.secrets.wildcard;
                      private_key = config.idr.secrets.wildcard;
                    };
                  }
                ];
              };
            };
          };
          socks = {
            imports = [top.self.modules.service.gost];
            idr.network.join = "matrix";
            idr.gost.upstream = edge.egress.forwardProxy.url;
          };
          matrix = {
            imports = [top.self.modules.service.continuwuity top.self.modules.service.envoy-gateways];
            idr.mesh.id = host.matrix;
            idr.mesh.peers.${host.gateway}.inbound.http = {
              proto = "tcp";
              port = 8008;
            };
            idr.network.dns.upstream = "physical";
            idr.envoy.gateways.edge = {
              id = host.gateway;
              psk.exec = "printf %s ${meshFixture.psk}";
              egress = {
                listeners = [];
                forwardProxy = {
                  allowPublic = true;
                  tls = false;
                  ports = [8448];
                };
              };
              ingress.envoy = {
                meshClusters.matrix = {
                  peer = host.matrix;
                  port = 8008;
                };
                resources.routes = [
                  {
                    name = "https";
                    virtual_hosts = [
                      {
                        name = "matrix";
                        domains = ["${name}.example.test" "${name}.example.test:8448"];
                        routes = [
                          {
                            match.prefix = "/_matrix/";
                            route.cluster = "matrix";
                          }
                        ];
                      }
                    ];
                  }
                ];
              };
            };
            idr.continuwuity.settings.global = {
              server_name = "${name}.example.test";
              allow_federation = true;
              trusted_servers = [];
              proxy.by_domain = [
                {
                  url = "socks5://127.0.0.1:1080";
                  exclude = ["${bridge}.mesh"];
                }
              ];
            };
            systemd.service.after = ["socks.service"];
          };
        };
      };
      receiver = pkgs.pkgsLinux.writers.writePython3 "appservice" {} ''
        import json
        import socket
        from http.server import HTTPServer, BaseHTTPRequestHandler


        class Bridge(BaseHTTPRequestHandler):
            def handle_request(self):
                ping = self.path == "/_matrix/app/v1/ping"
                push = self.path.startswith("/_matrix/app/v1/transactions/")
                if not (ping or push) or "?" in self.path:
                    return self.send_error(404)
                if self.headers.get("Authorization") != "Bearer hs-fixture":
                    return self.send_error(403)
                size = int(self.headers["Content-Length"])
                payload = json.loads(self.rfile.read(size))
                for event in payload.get("events", []):
                    if (event.get("state_key") == "@managed_bot:alpha.example.test"
                            and event["content"].get("membership") == "invite"):
                        print("invited", event["room_id"], flush=True)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"{}")

            do_POST = do_PUT = handle_request

            def log_message(self, *args):
                pass


        HTTPServer.address_family = socket.AF_INET6
        HTTPServer(("::", 8080), Bridge).serve_forever()
      '';
      rawRegistration = pkgs.writeText "extra-registration.json" (builtins.toJSON {
        id = "extra";
        url = null;
        sender_localpart = "extra_bot";
        as_token = "extra-in";
        hs_token = "extra-out";
        namespaces = {};
      });
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "continuwuity";
      nodes = lib.mkMerge [
        (lib.mapAttrs server hosts)
        {
          alpha = {
            system.services = {
              bridge = {
                imports = [top.self.modules.service.mesh];
                idr.mesh.id = bridge;
                idr.mesh.peers.${hosts.alpha.matrix} = {
                  psk = meshFixture.secret "psk";
                  inbound.http = {
                    proto = "tcp";
                    port = 8080;
                  };
                };
                process.argv = [receiver];
                systemd.service.serviceConfig.DynamicUser = true;
              };
              matrix = {config, ...}: {
                idr.mesh.peers.${bridge}.psk = meshFixture.secret "psk";
                idr.secrets = {
                  as-token.exec = "printf %s as-fixture";
                  hs-token.exec = "printf %s hs-fixture";
                  raw-bridge.exec = "cat ${rawRegistration}";
                  captcha.exec = "printf %s captcha-fixture";
                };
                idr.continuwuity = {
                  appservices.managed = {
                    url = "http://${bridge}.mesh:8080";
                    sender_localpart = "managed_bot";
                    as_token = config.idr.secrets.as-token;
                    hs_token = config.idr.secrets.hs-token;
                    namespaces.users = [
                      {
                        regex = "@managed_.*:alpha[.]example[.]test";
                        exclusive = true;
                      }
                    ];
                  };
                  settings.global.appservice_registration_files.extra = config.idr.secrets.raw-bridge;
                  settings.global.recaptcha_private_site_key = config.idr.secrets.captcha;
                };
              };
            };
            specialisation.removed.configuration.system.services.matrix = {config, ...}: {
              idr.secrets.oidc.exec = "printf %s oidc-fixture";
              idr.continuwuity = {
                appservices = lib.mkForce {};
                settings.global = {
                  admins_list = ["@alice:alpha.example.test"];
                  admins_from_room = false;
                  oauth.oidc = {
                    discovery_url = "https://127.0.0.1:19999";
                    client_id = "matrix";
                    client_secret_file = config.idr.secrets.oidc;
                  };
                };
              };
            };
          };
        }
      ];
      defaults.virtualisation = {
        cores = lib.mkForce 4;
        memorySize = lib.mkForce 3072;
      };
      testScript =
        meshFixture.script
        + builtins.readFile ./client.py
        + ''
          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          token_file = "/run/continuwuity-matrix/first-account-token"
          api = "/_matrix/client/v3"
          first = Matrix(alpha, "matrix")
          second = Matrix(beta, "matrix")

          def ready(machine):
              machine.wait_for_unit("matrix.service")
              machine.wait_until_succeeds(inside("curl -fsS http://[::1]:8008/_matrix/client/versions", "matrix"))

          def whoami(token):
              return first.request("GET", f"{api}/account/whoami", token=token)["user_id"]

          with subtest("a declared bridge leaves first administrator registration available after restart"):
              ready(alpha)
              initial = alpha.succeed(f"cat {token_file}").strip()
              assert initial and whoami("as-fixture") == "@managed_bot:alpha.example.test"
              alpha.succeed("systemctl restart matrix")
              ready(alpha)
              current = alpha.succeed(f"cat {token_file}").strip()
              assert initial != current
              first.register("alice", "synthetic-alice", current)
              alpha.fail(f"test -f {token_file}")
              first.request("POST", f"{api}/register", {"username":"later"}, status=403)
              alice = first.login("alice", "synthetic-alice")
              assert whoami(alice) == "@alice:alpha.example.test"
              admin_room, = first.request("GET", f"{api}/joined_rooms", token=alice)["joined_rooms"]

          def command(text):
              event = first.send(alice, admin_room, "!admin " + text)
              replies = []

              def received(_):
                  for message in first.request("GET", f"{api}/rooms/{admin_room}/messages?dir=b&limit=10", token=alice)["chunk"]:
                      content = message["content"]
                      reply = content.get("m.relates_to", {}).get("m.in_reply_to", {})
                      if reply.get("event_id") == event:
                          replies.append(content["body"])
                          return True
                  return False

              retry(received, timeout_seconds=20)
              return replies[0]

          with subtest("the bridge authenticates both ways and the administrator manages a separate registration"):
              alpha.wait_for_unit("bridge.service")
              wait_registered(alpha, "bridge")
              first.request("POST", "/_matrix/client/v1/appservice/managed/ping", {}, "as-fixture")
              assert whoami("extra-in") == "@extra_bot:alpha.example.test"
              manual = {
                  "id": "manual", "url": None, "sender_localpart": "manual_bot",
                  "as_token": "manual-in", "hs_token": "manual-out", "namespaces": {},
              }
              response = command("appservices register\n```yaml\n" + json.dumps(manual) + "\n```")
              assert "registered with ID: manual" in response, response
              assert whoami("manual-in") == "@manual_bot:alpha.example.test"
              response = command("server show-config")
              assert "alpha.example.test" in response and "captcha-fixture" not in response
              for query in ("appservices show managed", "query appservice get-registration managed", "appservices unregister managed"):
                  response = command(query)
                  assert "managed by a registration file" in response, response
                  assert "as-fixture" not in response and "hs-fixture" not in response
              assert whoami("as-fixture") == "@managed_bot:alpha.example.test"
              room = first.request("POST", f"{api}/createRoom", {"room_alias_name":"chat", "preset":"public_chat"}, alice)["room_id"]
              first.request("POST", f"{api}/rooms/{room}/invite", {"user_id": "@managed_bot:alpha.example.test"}, alice)
              alpha.wait_until_succeeds(f"journalctl -u bridge | grep -F {shlex.quote('invited ' + room)}", timeout=20)

          with subtest("two homeservers federate via SRV over SOCKS and Envoy"):
              ready(beta)
              bob = second.register("bob", "synthetic-bob", beta.succeed(f"cat {token_file}").strip())
              # Local registration precedes the gateway getting a healthy endpoint.
              for machine, peer, address in ((alpha, "beta", "${hosts.beta.ip}"), (beta, "alpha", "${hosts.alpha.ip}")):
                  machine.wait_until_succeeds(inside(
                      "curl -fsS --max-time 5 --socks5 127.0.0.1:1080 "
                      f"--resolve {peer}.example.test:8448:{address} "
                      f"https://{peer}.example.test:8448/_matrix/federation/v1/version", "matrix"), timeout=45)

              # The VM clocks differ by up to a second, and each server stamps its own events.
              def clock_passes(machine, other):
                  now = other.succeed("date +%s%3N").strip()
                  machine.wait_until_succeeds(f"test $(date +%s%3N) -gt {now}", timeout=20)

              # A join timestamp before room creation is rejected.
              clock_passes(beta, alpha)
              joined = second.request("POST", f"{api}/join/%23chat:alpha.example.test", {}, bob)
              assert joined["room_id"] == room
              # Beta keeps events stamped before its join out of the timeline.
              clock_passes(alpha, beta)
              event = first.send(alice, room, "Across two homeservers")

              def delivered(_):
                  messages = second.request("GET", f"{api}/rooms/{room}/messages?dir=b&limit=15", token=bob)
                  return any(m["event_id"] == event and m["content"]["body"] == "Across two homeservers" for m in messages["chunk"])

              retry(delivered, timeout_seconds=45)

          with subtest("removing a declaration revokes only that bridge and preserves accounts"):
              alpha.succeed("/run/booted-system/specialisation/removed/bin/switch-to-configuration test")
              ready(alpha)
              first.request("GET", f"{api}/account/whoami", token="as-fixture", status=401)
              assert whoami("manual-in") == "@manual_bot:alpha.example.test"
              assert whoami("extra-in") == "@extra_bot:alpha.example.test"
              assert whoami(alice) == "@alice:alpha.example.test"
              alpha.fail(f"test -f {token_file}")
              login = inside("curl -sS -o /dev/null -w '%{http_code}' http://[::1]:8008/_continuwuity/account/login", "matrix")
              assert alpha.succeed(login).strip() == "503"
              journal = alpha.succeed("journalctl -u matrix --no-pager")
              for secret in (initial, current, "as-fixture", "hs-fixture", "extra-in", "extra-out", "oidc-fixture", "captcha-fixture"):
                  assert secret not in journal
        '';
    });
  };
}
