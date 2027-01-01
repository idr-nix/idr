top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    attachment = import ../../testing/mesh-attachment.nix {inherit top lib pkgs;};
    promql = import ../../telemetry/checks/promql.nix {inherit lib;};
    # Route publicly scoped origin addresses only on the test LAN.
    public4 = "93.184.216.34";
    public6 = "2606:2800:220:1::1";
    alpha6 = "fd45:6849:d7ce:1::1";
    beta6 = "fd45:6849:d7ce:1::2";
    runtime4 = "customer.example.test";
    runtime6 = "customer-v6.example.test";
    named = "allowlisted.example.test";
    wrongCertificate = "wrong-cert.example.test";
    privateOrigin = "private.example.test";
    gatewayId = "666666666666";
    workerId = "777777777777";
    outsiderId = "999999999999";
    podsId = "555555555555";
    port = 3128;
    limitedPort = 3129;
    inspectedPort = 3131;
    decryptedPort = 3132;
    unverifiedPort = 3133;
    edgePort = 3134;
    edgeId = "444444444444";
    ingressPort = 8081;
    staticPort = 8082;
    ingress = "fixture-ingress";
    staticEgress = "fixture-static-egress";
    staticDomain = "static.example.test";
    typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
    appChain = name: {
      inherit name;
      filters = [
        {
          name = "envoy.filters.network.http_connection_manager";
          typed_config =
            typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
            // {
              stat_prefix = name;
              rds.route_config_name = ingress;
              http_filters = [
                {
                  name = "envoy.filters.http.router";
                  typed_config = typed "filters.http.router.v3.Router";
                }
              ];
            };
        }
      ];
    };
    proxy = "http://${gatewayId}.mesh:${toString port}";
    limitedProxy = "http://${gatewayId}.mesh:${toString limitedPort}";
    records = "/run/forward-proxy-hosts";
    pki = pkgs.runCommand "envoy-forward-proxy-pki" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj /CN=forward-proxy-test-ca -keyout ca.key -out $out/ca.pem
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -subj /CN=${runtime4} -keyout $out/origin.key -out origin.csr
      printf 'subjectAltName=DNS:${runtime4},DNS:${runtime6},DNS:${named}\n' > extensions
      openssl x509 -req -in origin.csr -CA $out/ca.pem -CAkey ca.key -CAcreateserial -days 3650 \
        -extfile extensions -out $out/origin.pem
    '';
    handshakeProbe = pkgs.writeText "forward-proxy-handshake.py" ''
      from contextlib import closing
      from http.client import HTTPConnection, HTTPResponse
      import ssl

      origin = "${named}"
      for name, protocol, expected in [
          (origin, "http/1.1", True),
          (None, "http/1.1", False),
          (origin, "mqtt", False),
      ]:
          with closing(HTTPConnection("${gatewayId}.mesh", ${toString inspectedPort}, timeout=8)) as proxy:
              proxy.set_tunnel(origin, 443)
              proxy.connect()
              context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
              # The curl checks verify trust. This probe tests handshake selection.
              context.check_hostname = False
              context.verify_mode = ssl.CERT_NONE
              context.set_alpn_protocols([protocol])
              try:
                  with context.wrap_socket(proxy.sock, server_hostname=name):
                      accepted = True
              except (ssl.SSLError, ConnectionResetError):
                  accepted = False
              assert accepted == expected, (name, protocol, accepted)

      with closing(HTTPConnection("${gatewayId}.mesh", ${toString decryptedPort}, timeout=8)) as proxy:
          proxy.set_tunnel("${runtime4}", 443)
          proxy.connect()
          context = ssl.create_default_context(cafile="/etc/ssl/certs/ca-certificates.crt")
          with context.wrap_socket(proxy.sock, server_hostname="${runtime6}") as connection:
              connection.sendall(b"GET /hook HTTP/1.1\r\nHost: ${runtime4}\r\nConnection: close\r\n\r\n")
              with closing(HTTPResponse(connection)) as response:
                  response.begin()
                  assert response.status == 403, response.status
    '';
    socksProbe =
      pkgs.writers.writePython3 "socks-probe" {
        libraries = [pkgs.python3Packages.pysocks];
      } ''
        import socket
        import sys
        from select import select
        import socks


        def connect(host, port):
            return socks.create_connection(
                (host, port), timeout=8, proxy_type=socks.SOCKS5,
                proxy_addr="127.0.0.1", proxy_port=1080,
            )


        def denied(host, port):
            try:
                with connect(host, port):
                    raise AssertionError((host, port))
            except socks.GeneralProxyError as error:
                assert isinstance(error.socket_err, socks.SOCKS5Error), error


        if "outage" in sys.argv:
            denied("${public4}", 5222)
        else:
            payload = bytes(range(256))
            hosts = ["${public4}", "${public6}", "${runtime4}"]
            for host in hosts:
                with connect(host, 5222) as stream:
                    stream.sendall(payload)
                    assert stream.recv(len(payload), socket.MSG_WAITALL) == payload
            denied("${public4}", 20000)

        # A direct fallback would reach this socket even during a gateway outage.
        with socket.create_server(("127.0.0.1", 5222)) as origin:
            denied("127.0.0.1", 5222)
            assert not select([origin], [], [], 0)[0]
      '';
    idle = {
      process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
      systemd.service = {
        wantedBy = lib.mkOverride 900 [];
        serviceConfig.DynamicUser = true;
      };
    };
  in {
    checks.envoy-forward-proxy = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      gateway = edge: {
        imports = [
          top.self.modules.service.envoy
          nodes.alpha.system.services.app.idr.envoy.gateways.public.module
          nodes.alpha.system.services.worker.idr.envoy.gateways.outbound.module
          nodes.alpha.system.services.named.idr.envoy.gateways.outbound.module
          edge.idr.envoy.gateways.outbound.module
          pods.services.pods.idr.envoy.gateways.outbound.module
        ];
        idr.forwardProxy = {
          enable = true;
          # The test origin's CA, for the requests that the gateway decrypts.
          caBundle = "${pki}/ca.pem";
        };
        idr.envoy = {
          caSecret = meshFixture.secret "egress-ca";
          httpRedirect.enable = false;
          resources.listeners = [
            {
              name = ingress;
              address.socket_address = {
                address = "::";
                port_value = ingressPort;
              };
              filter_chains = [(appChain ingress)];
            }
            {
              name = staticEgress;
              address.socket_address = {
                address = "::";
                port_value = staticPort;
              };
            }
          ];
        };
        idr.network.links.physical.publish.https = {
          proto = "tcp";
          sources = top.idr-lib.allNetworks;
          port = ingressPort;
        };
        idr.mesh = {
          id = gatewayId;
          peers.${outsiderId} = {
            psk = meshFixture.secret "psk";
            # Admit the outsider to the port to exercise Envoy's source check.
            inbound.http = {
              proto = "tcp";
              inherit port;
            };
          };
        };
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
      nextPassword = {exec = "printf %s changed-test-password";};
      localGrant = nodes.alpha.system.services.edge.idr.envoy.gateways.outbound.egress.forwardProxies.machine.exposed.root;
      alpha4 = meshFixture.instances.alpha.address;
      appAddress = "${meshFixture.instances.alpha.id}.mesh";
      psk.exec = "printf %s ${meshFixture.psk}";
      collected = nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources;
      gostMetrics = collected.worker-socks.metrics.gost;
      gostAlertsScoped = source: let
        inherit (collected.${source}) alerts;
        selects = matcher: rule: lib.all (selector: lib.hasInfix selector rule.expr) [''source="${source}"'' matcher];
      in
        lib.all (selects ''endpoint="gost"'') alerts.idr-gost.group.rules
        && alerts.idr-gost-logs.language == "logql"
        && map (rule: rule.alert) alerts.idr-gost-logs.group.rules == ["IdrGostProxyAuthenticationFailing"]
        && lib.all (selects ''job="journal"'') alerts.idr-gost-logs.group.rules;
      # A service that runs as Pods alone.
      pods = attachment.declare meshFixture.prefix {
        pods = {
          restrictedEgress = true;
          declaration = {
            imports = [top.self.modules.service.envoy-gateways];
            idr.mesh.id = podsId;
            idr.envoy.gateways.outbound = {
              id = gatewayId;
              inherit psk;
              egress.listeners = [];
              egress.forwardProxy = {
                hostnames = [named];
                tls = false;
              };
            };
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "envoy-forward-proxy";
      defaults.environment.systemPackages = [pkgs.dig];

      nodes.alpha = {config, ...}: let
        machine = config.system.services.edge.idr.envoy.gateways.outbound.egress.forwardProxies.machine;
      in {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        specialisation.rotated.configuration.system.services.edge.idr.envoy.gateways.outbound.egress.forwardProxies.machine.passwords = lib.mkForce [nextPassword];
        idr.mesh.templates = pods.policies;
        # Transparent forwarding must coexist with a wildcard listener.
        idr.network.namespaces.root.links.edge.proxies.origin = {
          host = runtime4;
          port = 8443;
        };
        networking = {
          interfaces.eth1 = {
            ipv4.addresses = [
              {
                address = public4;
                prefixLength = 32;
              }
            ];
            ipv6.addresses = [
              {
                address = alpha6;
                prefixLength = 64;
              }
              {
                address = public6;
                prefixLength = 128;
              }
            ];
          };
          firewall.allowedTCPPorts = [53 80 443 5222 8443 20000];
          firewall.allowedUDPPorts = [53];
        };
        services.dnsmasq = {
          enable = true;
          resolveLocalQueries = false;
          settings = {
            no-resolv = true;
            no-hosts = true;
            listen-address = alpha4;
            bind-dynamic = true;
            local = "/example.test/";
            local-ttl = 1;
            addn-hosts = records;
          };
        };
        systemd.tmpfiles.rules = ["f ${records} 0644 root root -"];
        systemd.services.echo = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            DynamicUser = true;
            ExecStart = "${lib.getExe pkgs.socat} TCP6-LISTEN:5222,ipv6only=0,reuseaddr,fork EXEC:${lib.getExe' pkgs.coreutils "cat"}";
          };
        };
        services.nginx = {
          enable = true;
          appendHttpConfig = ''
            map $server_addr $origin_address {
              ${public4} public;
              ${public6} public;
              default private;
            }
            map "$http_x_forwarded_for:$http_x_envoy_external_address" $client_address_header {
              ":" "";
              default ":client-address-present";
            }
          '';
          virtualHosts.origin = {
            default = true;
            addSSL = true;
            sslCertificate = "${pki}/origin.pem";
            sslCertificateKey = "${pki}/origin.key";
            locations."= /hook".return = ''200 "$scheme:$host:$origin_address$client_address_header"'';
          };
          # A program in root that accepts a mesh peer's requests.
          virtualHosts.machine = {
            listen = [
              {
                addr = "127.0.0.1";
                port = 9080;
              }
            ];
            locations."/".return = "200 machine";
          };
          virtualHosts.origin-ports = {
            addSSL = true;
            # At every address, beside the transparent proxy at 8443.
            listen = [
              {
                addr = "0.0.0.0";
                port = 8443;
                ssl = true;
              }
              {
                addr = "[::]";
                port = 8443;
                ssl = true;
              }
              {
                addr = "0.0.0.0";
                port = 20000;
                ssl = true;
              }
              {
                addr = "[::]";
                port = 20000;
                ssl = true;
              }
            ];
            sslCertificate = "${pki}/origin.pem";
            sslCertificateKey = "${pki}/origin.key";
            locations."= /hook".return = ''200 "$scheme:$host:$origin_address$client_address_header"'';
          };
        };
        system.services = {
          # The fixture's mesh app serves its own HTTP origin on port 8080.
          app = {
            imports = [top.self.modules.service.envoy-gateways];
            idr.envoy.gateways.public = {
              id = gatewayId;
              inherit psk;
              ingress.routes = ingress;
              ingress.envoy.resources = {
                routes = [
                  {
                    name = ingress;
                    virtual_hosts = [
                      {
                        name = "fixture-app";
                        domains = ["*"];
                        routes = [
                          {
                            match.prefix = "/";
                            route.cluster = "fixture-app";
                          }
                        ];
                      }
                    ];
                  }
                ];
                clusters = [
                  {
                    name = "fixture-app";
                    type = "STRICT_DNS";
                    dns_lookup_family = "V6_ONLY";
                    load_assignment = {
                      cluster_name = "fixture-app";
                      endpoints = [
                        {
                          lb_endpoints = [
                            {
                              endpoint.address.socket_address = {
                                address = appAddress;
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
            };
          };
          worker = {config, ...}: {
            imports = [top.self.modules.service.envoy-gateways idle];
            idr.mesh.id = workerId;
            idr.mesh.peers.${edgeId}.psk = psk;
            idr.envoy.gateways.outbound = {
              id = gatewayId;
              inherit psk;
              egress.listeners = [];
              egress.forwardProxies = {
                public = {
                  allowPublic = true;
                  ports = [5222 8443];
                  tls = false;
                };
                limited = {
                  port = limitedPort;
                  hostnames = [named];
                  tls = false;
                  envoy.httpConnectionManager.stream_idle_timeout = "30s";
                  envoy.cluster.connect_timeout = "3s";
                };
                wide = {
                  port = 3130;
                  allowPublic = true;
                  allPorts = true;
                  tls = false;
                };
                inspected = {
                  port = inspectedPort;
                  hostnames = [named];
                };
                decrypted = {
                  port = decryptedPort;
                  allowPublic = true;
                  ports = [8443];
                  tlsPassthrough = true;
                };
                unverified = {
                  port = unverifiedPort;
                  hostnames = [wrongCertificate];
                  tlsVerifyUpstream = false;
                };
              };
              # Only decrypted requests show Coraza their headers.
              egress.coraza = {
                mode = "block";
                crs = false;
                beforeCRS = [''SecRule REQUEST_HEADERS:X-Policy-Test "@streq marked" "id:10001,phase:1,deny,status:403,log"''];
              };
            };
            systemd.service.environment = {
              HTTPS_PROXY = config.idr.envoy.gateways.outbound.egress.forwardProxies.public.url;
              SECONDARY_PROXY = config.idr.envoy.gateways.outbound.egress.forwardProxies.limited.url;
              WIDE_PROXY = config.idr.envoy.gateways.outbound.egress.forwardProxies.wide.url;
            };
          };
          worker-socks = {
            imports = [top.self.modules.service.gost ../../gost/alert-tests.nix];
            idr.network.join = "worker";
            idr.gost.upstream = config.system.services.worker.idr.envoy.gateways.outbound.egress.forwardProxies.public.url;
          };
          edge-socks = {config, ...}: {
            imports = [top.self.modules.service.gost];
            idr.network.join = "edge";
            idr.secrets = {
              password = lib.head machine.passwords;
              username = {
                secrets.PASSWORD = lib.head machine.passwords;
                exec = pkgs.writers.writeNu "proxy-username" ''
                  $"idr-($env.PASSWORD | hash sha256 | str substring 0..15)"
                '';
              };
            };
            idr.gost = {
              upstream = machine.url;
              connector.auth = {inherit (config.idr.secrets) username password;};
            };
          };
          named = {config, ...}: {
            imports = [top.self.modules.service.envoy-gateways idle];
            idr.mesh.id = "888888888888";
            idr.envoy.gateways.outbound = {
              id = gatewayId;
              inherit psk;
              egress.domains = [staticDomain];
              egress.listeners = [staticEgress];
              egress.envoy.resources.listeners = [
                {
                  name = staticEgress;
                  filter_chains = [(appChain staticEgress)];
                }
              ];
              egress.forwardProxy = {
                hostnames = [named];
                allowHttp = true;
                tls = false;
              };
              egress.forwardProxies.decrypted = {
                port = decryptedPort;
                allowPublic = true;
              };
            };
            systemd.service.environment = {
              HTTPS_PROXY = config.idr.envoy.gateways.outbound.egress.forwardProxy.url;
              http_proxy = config.idr.envoy.gateways.outbound.egress.forwardProxy.url;
            };
          };
          # The gateway's client, with a forward proxy for the
          # machine's programs, and the worker, which reaches the machine.
          edge = {
            imports = [top.self.modules.service.envoy-gateways];
            idr.mesh.id = edgeId;
            idr.network.links.root.proxies.ingress = {
              listen = "[::]:9000";
              target = "127.0.0.1:9080";
            };
            idr.envoy.gateways.outbound = {
              id = gatewayId;
              inherit psk;
              egress.hosts = ["${runtime4}:8443"];
              egress.forwardProxies.machine = {
                exposeTo = ["root"];
                port = edgePort;
                allowPublic = true;
                tls = false;
                passwords = [{exec = "printf %s test-proxy-password";} nextPassword];
              };
            };
            idr.mesh.peers.${workerId} = {
              inherit psk;
              inbound.http = {
                proto = "tcp";
                port = 9000;
              };
            };
          };
          outsider = {
            imports = [top.self.modules.service.mesh];
            systemd.service.wantedBy = lib.mkOverride 900 [];
            idr.mesh.healthChecks.access = {
              exec = [(lib.getExe' pkgs.coreutils "test") "-e" "/run/outsider-ready"];
              intervalSeconds = 1;
              successThreshold = 1;
            };
            idr.mesh = {
              id = outsiderId;
              peers.${gatewayId}.psk = meshFixture.secret "psk";
            };
            systemd.service.environment.HTTPS_PROXY = proxy;
          };
        };
      };

      nodes.beta = {nodes, ...}: {
        networking = {
          interfaces.eth1 = {
            ipv6.addresses = [
              {
                address = beta6;
                prefixLength = 64;
              }
            ];
            ipv4.routes = [
              {
                address = public4;
                prefixLength = 32;
                via = alpha4;
              }
            ];
            ipv6.routes = [
              {
                address = public6;
                prefixLength = 128;
                via = alpha6;
              }
            ];
          };
          firewall.filterForward = true;
        };
        idr.network.dns.nameservers = [alpha4];
        system.services.gateway = gateway nodes.alpha.system.services.edge;
        specialisation.rotated.configuration.system.services.gateway = lib.mkForce (gateway nodes.alpha.specialisation.rotated.configuration.system.services.edge);
        systemd.tmpfiles.rules = ["C /run/mesh-test-secrets/egress-ca 0400 root root - ${pkgs.writeText "egress-ca" "public-test-forward-proxy-ca"}"];
      };

      testScript = assert promql.tested "worker-socks" nodes.alpha.system.services.worker-socks {inherit (collected.worker-socks.alerts) idr-gost;};
      assert lib.assertMsg (lib.all gostAlertsScoped ["worker-socks" "edge-socks"]) "Each GOST adapter's alert groups must reach the collector and select its own metrics and journal.";
        meshFixture.script
        + attachment.script
        + ''
          import re
          import shlex

          curl = "${lib.getExe pkgs.curl} --silent --show-error --connect-timeout 4 --max-time 8 --cacert ${pki}/ca.pem"
          gateway_admin = f"{curl} --fail --unix-socket /run/idr-envoy-gateway/admin"
          gateway_ingress = f"{curl} --fail --noproxy '*' 'http://[${beta6}]:${toString ingressPort}/'"
          static_request = inside(f"{curl} --fail --noproxy '*' 'http://${staticDomain}:${toString staticPort}/'", "named")
          dns_stats = f"{gateway_admin} 'http://localhost/stats?format=json&filter=dns_address_filter_out'"
          worker_rejects = (
              '[.stats[] | select(.name | startswith("dns_cache.idr-forward-proxy-${workerId}")) | .value] | add // 0'
          )
          webhook = "https://${runtime4}/hook"
          webhook_v6 = "https://${runtime6}/hook"

          def proxy_request(service, url, extra="--fail", secondary=False):
              command = f"{curl} {extra} {shlex.quote(url)}"
              if secondary:
                  command = "${lib.getExe pkgs.bash} -c " + shlex.quote(f'HTTPS_PROXY="$SECONDARY_PROXY" exec {command}')
              return inside(command, service).replace("--net --", "--net --env --")

          def wide_request(url, extra="--fail"):
              command = "${lib.getExe pkgs.bash} -c " + shlex.quote(f'HTTPS_PROXY="$WIDE_PROXY" exec {curl} {extra} {shlex.quote(url)}')
              return inside(command, "worker").replace("--net --", "--net --env --")

          def set_records(ipv4, ipv6):
              hosts = f"{ipv4} ${runtime4}\n{ipv6} ${runtime6}\n${public4} ${named} ${wrongCertificate}\n${alpha4} ${privateOrigin}\n"
              alpha.succeed(f"printf %s {shlex.quote(hosts)} > ${records}", "systemctl reload dnsmasq.service")
              for name, record, address in [("${runtime4}", "A", ipv4), ("${runtime6}", "AAAA", ipv6)]:
                  beta.wait_until_succeeds(
                      inside(f"dig +short +time=1 +tries=1 {name} {record}", "gateway")
                      + f" | grep -Fx {address}",
                      timeout=30,
                  )

          def connect_result(service, url, secondary=False, extra=""):
              return alpha.execute(proxy_request(
                  service, url, f"{extra} --output /dev/null --write-out 'CONNECT %{{http_connect}}'", secondary=secondary,
              ))

          setup_mesh()
          alpha.wait_for_unit("nginx.service")
          alpha.wait_for_unit("dnsmasq.service")
          beta.succeed("systemctl start gateway.service")
          wait_registered(beta, "gateway")
          alpha.succeed("systemctl start worker.service named.service outsider.service")
          for service in ["worker", "named", "outsider"]:
              wait_registered(alpha, service)

          with subtest("a namespace with probes needs no application"):
              alpha.wait_until_succeeds("idr-mesh status | jq -e '.workloads.outsider.checks.access == \"fail\"'")
              alpha.succeed("touch /run/outsider-ready")
              alpha.wait_until_succeeds("idr-mesh status | jq -e '.workloads.outsider.ready'")

          with subtest("route ingress and static egress on the forward proxy gateway to a mesh app"):
              assert alpha.wait_until_succeeds(gateway_ingress, timeout=60).strip() == "alpha"
              assert alpha.wait_until_succeeds(static_request, timeout=60).strip() == "alpha"
              alpha.fail(f"{curl} --noproxy '*' 'http://[${beta6}]:${toString port}/'")

          with subtest("tunnel verified HTTPS to runtime DNS names over IPv4 and IPv6"):
              set_records("${public4}", "${public6}")
              for url, host in [(webhook, "${runtime4}"), (webhook_v6, "${runtime6}")]:
                  assert alpha.wait_until_succeeds(proxy_request("worker", url), timeout=60).strip() == f"https:{host}:public"

          with subtest("a grant's ports and allPorts reach HTTPS on other ports"):
              custom = alpha.wait_until_succeeds(proxy_request("worker", "https://${runtime4}:8443/hook"), timeout=60)
              assert custom.strip() == "https:${runtime4}:public", custom
              wide = alpha.wait_until_succeeds(wide_request("https://${runtime4}:20000/hook"), timeout=60)
              assert wide.strip() == "https:${runtime4}:public", wide
              status, output = connect_result("named", "https://${named}:8443/hook")
              assert status != 0 and "CONNECT 403" in output, (status, output)

          with subtest("a worker tunnels binary traffic through its loopback SOCKS5 adapter"):
              alpha.wait_for_unit("worker-socks.service")
              listeners = alpha.succeed(inside("ss -Hlnt 'sport = :1080'", "worker"))
              assert [line.split()[3] for line in listeners.splitlines()] == ["127.0.0.1:1080"], listeners
              probe = inside("${socksProbe}", "worker")
              scrape = inside(f"{curl} --fail --noproxy '*' http://${gostMetrics.address}${gostMetrics.path}", "telemetry-collector")

              # The metrics that the alerts use have one series each.
              def gost_metrics():
                  lines = alpha.wait_until_succeeds(scrape, timeout=60).splitlines()
                  return {re.split("[{ ]", line)[0]: float(line.split()[-1]) for line in lines if not line.startswith("#")}

              dials = "gost_chain_node_connect_duration_seconds_count"
              failures = "gost_chain_errors_total"
              alpha.succeed(probe)
              # Three tunnels and two refusals, which reach the proxy too.
              reachable = gost_metrics()
              assert reachable[dials] >= 5 and failures not in reachable, reachable
              assert reachable["gost_chain_node_connect_duration_seconds_sum"] > 0, reachable
              assert 0 < reachable["process_open_fds"] < reachable["process_max_fds"], reachable
              # GOST logs every proxy refusal alike, so this 403 covers the format that the 407 alert matches.
              alpha.wait_until_succeeds(
                  "journalctl --output=cat -u worker-socks.service"
                  " | grep -F '\"kind\":\"service\"' | grep -cE '\"msg\":\"403[ \"]'",
                  timeout=30,
              )
              alpha.succeed(
                  inside("nft add table inet outage", "worker"),
                  inside("nft 'add chain inet outage output { type filter hook output priority -50; }'", "worker"),
                  inside("nft 'add rule inet outage output tcp dport ${toString port} reject with tcp reset'", "worker"),
                  probe + " outage",
                  inside("nft delete table inet outage", "worker"),
              )
              outage = gost_metrics()
              assert outage[failures] >= 2 and outage[dials] == reachable[dials], outage
              alpha.succeed(probe)

          with subtest("namespace proxies carry transparent, authenticated and inbound connections"):
              alpha.wait_for_unit("edge.service")
              wait_registered(alpha, "edge")
              alpha.succeed("test $(systemctl show -p MainPID --value edge) = 0",
                            "grep -Fxq no_proxy=${runtime4} ${localGrant.environment.path}")
              origin = "--fail --silent --show-error --cacert ${pki}/ca.pem"
              host = alpha.wait_until_succeeds(f"curl {origin} https://${runtime4}:8443/hook", timeout=60)
              assert host.strip() == "https:${runtime4}:public", host
              proxied = alpha.wait_until_succeeds(f"curl {origin} --proxy \"$(cat ${localGrant.url.path})\" https://${named}/hook", timeout=60)
              assert proxied.strip() == "https:${named}:public", proxied
              alpha.fail(f"curl {origin} --proxy http://${localGrant.address}:${toString edgePort} https://${named}/hook")
              alpha.fail(f"curl {origin} --proxy http://idr-0:wrong@${localGrant.address}:${toString edgePort} https://${named}/hook")
              machine = alpha.wait_until_succeeds(inside("curl --fail --silent http://${edgeId}.mesh:9000/", "worker"), timeout=60)
              assert machine.strip() == "machine", machine

          with subtest("one worker selects between proxy listeners with independent policies"):
              allowed = proxy_request("worker", "https://${named}/hook", secondary=True)
              assert alpha.wait_until_succeeds(allowed, timeout=60).strip() == "https:${named}:public"
              status, output = connect_result("worker", webhook, secondary=True)
              assert status != 0 and "CONNECT 403" in output, (status, output)

              beta.succeed(
                  f"{gateway_admin} http://localhost/config_dump"
                  + " | jq -e 'any(.. | objects; .stat_prefix? == \"idr-forward-proxy-${toString limitedPort}-${workerId}\" and .stream_idle_timeout? == \"30s\")"
                  + " and any(.. | objects; .name? == \"idr-forward-proxy-${toString limitedPort}-${workerId}\" and .connect_timeout? == \"3s\")'"
              )

          with subtest("give each peer only its configured protocol and hostname access"):
              https = alpha.wait_until_succeeds(proxy_request("named", "https://${named}/hook"), timeout=60)
              assert https.strip() == "https:${named}:public", https
              # The origin flags nonempty X-Forwarded-For and X-Envoy-External-Address headers.
              http = alpha.wait_until_succeeds(proxy_request("named", "http://${named}/hook"), timeout=60)
              assert http.strip() == "http:${named}:public", http
              status, output = connect_result("named", "https://${named}/hook", extra="--proxy ${limitedProxy}")
              assert status == 7 and "CONNECT 000" in output, (status, output)
              for service, url in [("named", webhook), ("worker", "https://${runtime4}:80/hook")]:
                  status, output = connect_result(service, url)
                  assert status != 0 and "CONNECT 403" in output, (status, output)
              result = alpha.succeed(proxy_request(
                  "worker", "http://${runtime4}/hook",
                  "--proxy ${proxy} --output /dev/null --write-out '%{http_code}'",
              ))
              assert result.strip() == "403", result

              # The outsider has a mesh route and a firewall opening.
              wait_mesh_idle(alpha, "outsider")
              wait_mesh_idle(beta, "gateway")
              alpha.wait_until_succeeds(inside("getent ahostsv6 ${gatewayId}.mesh", "outsider"), timeout=60)

              def outsider_rejected(last):
                  status, output = connect_result("outsider", webhook)
                  if status == 28 and not last:
                      return False
                  assert status in (52, 56) and "CONNECT 000" in output, (status, output)
                  return True

              retry(outsider_rejected, timeout_seconds=60)

          with subtest("a Pod's HTTPS passes through to the hostnames of its grant"):
              pod = Attachment(alpha, "pods", "pod")
              pod.wait_connected(beta, "gateway")

              def pod_request(url, port=${toString port}, extra="--fail"):
                  return pod.inside(f"{curl} {extra} --proxy http://[{pod.peer('${gatewayId}')}]:{port} {url}")

              # curl trusts the origin's CA alone: the gateway decrypts nothing.
              assert alpha.succeed(pod_request("https://${named}/hook")).strip() == "https:${named}:public"
              _, output = alpha.execute(pod_request(webhook, extra="--output /dev/null --write-out 'CONNECT %{http_connect}'"))
              assert "CONNECT 403" in output, output
              code, _ = alpha.execute(pod_request("https://${named}/hook", ${toString limitedPort}))
              assert code == 7, code
              pod.detach()
              pod.wait_gone(beta, "gateway")

          with subtest("keep the worker offline outside the proxy"):
              for url, name, address in [(webhook, "${runtime4}", "${public4}"), (webhook_v6, "${runtime6}", "[${public6}]")]:
                  extra = f"--fail --noproxy '*' --resolve {shlex.quote(f'{name}:443:{address}')}"
                  beta.succeed(f"{curl} {extra} {url}")
                  alpha.fail(proxy_request("worker", url, extra))

          with subtest("block refreshed DNS answers pointing to reachable private addresses"):
              for url, name, address in [(webhook, "${runtime4}", "${alpha4}"), (webhook_v6, "${runtime6}", "[${alpha6}]")]:
                  direct = f"{curl} --fail --noproxy '*' --resolve {shlex.quote(f'{name}:443:{address}')} {url}"
                  assert beta.succeed(direct).strip() == f"https:{name}:private"

              initial = int(beta.succeed(f"{dns_stats} | jq {shlex.quote(worker_rejects)}"))
              set_records("${alpha4}", "${alpha6}")
              # The pinned resolver refreshes each address after 60 seconds. Envoy keeps the last permitted address.
              beta.wait_until_succeeds(
                  f"{dns_stats} | jq -e " + shlex.quote(f"({worker_rejects}) >= {initial + 2}"), timeout=100,
              )
              assert alpha.succeed(proxy_request("worker", webhook)).strip() == "https:${runtime4}:public"
              assert alpha.succeed(proxy_request("worker", webhook_v6)).strip() == "https:${runtime6}:public"

          with subtest("reject private destinations on their first lookup and as IP literals"):
              for host in ["${privateOrigin}", "${alpha4}", "[${alpha6}]"]:
                  status, output = connect_result("worker", f"https://{host}/hook")
                  assert status != 0 and "CONNECT 503" in output, (host, status, output)

          # The worker trusts its egress's CA and the system's, not the origin's:
          # a request that succeeds without --cacert was decrypted.
          tls_curl = "${lib.getExe pkgs.curl} --silent --show-error --connect-timeout 4 --max-time 8"

          def tls_request(port, url, extra="--fail", service="worker"):
              return inside(f"{tls_curl} --proxy http://${gatewayId}.mesh:{port} {extra} {shlex.quote(url)}", service)

          def tls_code(port, url, extra=""):
              return alpha.succeed(tls_request(port, url, f"{extra} --output /dev/null --write-out '%{{http_code}}'")).strip()

          with subtest("decrypt a hostname grant's HTTPS, check each request against its policy and Coraza"):
              reply = alpha.wait_until_succeeds(tls_request(${toString inspectedPort}, "https://${named}/hook"), timeout=90)
              assert reply.strip() == "https:${named}:public", reply
              assert tls_code(${toString inspectedPort}, "https://${named}/hook", "-H 'X-Policy-Test: marked'") == "403"
              # A grant without tls carries the same request encrypted, past Coraza.
              plain = alpha.succeed(proxy_request("worker", "https://${named}/hook", "--fail -H 'X-Policy-Test: marked'", secondary=True))
              assert plain.strip() == "https:${named}:public", plain
              # A tunnel to an allowed name carries no request for another.
              assert tls_code(${toString inspectedPort}, "https://${named}/hook", "-H 'Host: ${runtime4}'") == "403"
              # Without tlsPassthrough, a tunnel that is not HTTPS is refused.
              status, output = alpha.execute(tls_request(${toString inspectedPort}, "http://${named}:443/hook", "--proxytunnel"))
              assert status != 0, (status, output)
              alpha.succeed(inside("${lib.getExe pkgs.python3} ${handshakeProbe}", "worker"))

          with subtest("decrypt any public name with a certificate signed for it on demand"):
              # This grant's own DNS cache has kept no earlier public address.
              set_records("${public4}", "${public6}")
              reply = alpha.wait_until_succeeds(tls_request(${toString decryptedPort}, webhook), timeout=90)
              assert reply.strip() == "https:${runtime4}:public", reply
              verbose = alpha.succeed(tls_request(${toString decryptedPort}, webhook, "--fail --verbose --output /dev/null") + " 2>&1")
              assert "gateway signer CA" in verbose, verbose
              assert tls_code(${toString decryptedPort}, webhook, "-H 'X-Policy-Test: marked'") == "403"
              # A client that offers no protocol by ALPN is decrypted too.
              reply = alpha.succeed(tls_request(${toString decryptedPort}, webhook_v6, "--fail --no-alpn"))
              assert reply.strip() == "https:${runtime6}:public", reply
              peer = alpha.succeed(tls_request(${toString decryptedPort}, webhook_v6, service="named"))
              assert peer.strip() == "https:${runtime6}:public", peer
              assert tls_code(${toString decryptedPort}, webhook, "-H 'Host: ${runtime6}'") == "403"
              custom_port = "https://${runtime4}:8443/hook"
              reply = alpha.succeed(tls_request(${toString decryptedPort}, custom_port))
              assert reply.strip() == "https:${runtime4}:public", reply
              assert tls_code(${toString decryptedPort}, custom_port, "-H 'Host: ${runtime4}'") == "403"
              # With tlsPassthrough, what is not HTTPS reaches the destination as
              # it is: plain HTTP to its HTTPS port, which nginx answers itself.
              assert tls_code(${toString decryptedPort}, "http://${runtime4}:443/hook", "--proxytunnel") == "400"

          with subtest("skip upstream certificate verification for a selected grant"):
              # The origin's certificate is trusted by the gateway and lacks this name.
              url = "https://${wrongCertificate}/hook"
              assert tls_code(${toString decryptedPort}, url) == "503"
              reply = alpha.succeed(tls_request(${toString unverifiedPort}, url))
              assert reply.strip() == "https:${wrongCertificate}:public", reply
              assert tls_code(${toString unverifiedPort}, url, "-H 'X-Policy-Test: marked'") == "403"

          with subtest("reload the gateway serving the mesh app and the forward proxy"):
              gateway_pid = "systemctl show gateway.service --property=MainPID --value"
              pid = beta.succeed(gateway_pid)
              beta.succeed("systemctl reload gateway.service")
              assert beta.succeed(gateway_pid) == pid
              assert alpha.succeed(gateway_ingress).strip() == "alpha"
              assert alpha.succeed(static_request).strip() == "alpha"
              assert alpha.succeed(proxy_request("named", "https://${named}/hook")).strip() == "https:${named}:public"
              assert alpha.succeed(tls_request(${toString decryptedPort}, webhook)).strip() == "https:${runtime4}:public"

          with subtest("rotate the exposed password while the gateway accepts both"):
              check = f"curl {origin} --proxy \"$(cat ${localGrant.url.path})\" https://${named}/hook"
              socks_check = inside(f"curl {origin} --proxy socks5h://127.0.0.1:1080 https://${named}/hook", "edge-socks")
              old = check.replace("${localGrant.url.path}", "/run/previous-proxy-url")
              alpha.succeed("cp ${localGrant.url.path} /run/previous-proxy-url", old, socks_check)
              alpha.succeed("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test")
              alpha.fail("cmp ${localGrant.url.path} /run/previous-proxy-url")
              alpha.wait_until_succeeds(check, timeout=30)
              alpha.succeed(old)
              beta.succeed("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test")
              alpha.wait_until_fails(old, timeout=30)
              alpha.succeed(check, socks_check)
              logs = alpha.succeed("journalctl -u edge-socks.service --no-pager").lower()
              assert "test-proxy-password" not in logs and "changed-test-password" not in logs
              assert "proxy-authorization" not in logs and "basic " not in logs
        '';
    });
  };
}
