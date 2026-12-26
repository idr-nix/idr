# Envoy accepts RTMP from an encoder and allows URL pulls only from a test
# origin. The origin uses a publicly scoped address confined to the test LAN.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    ffmpeg = lib.getExe guest.ffmpeg-headless;
    clip = guest.runCommand "ingress-media" {} ''
      mkdir "$out"
      cd "$out"
      ${ffmpeg} -loglevel error -f lavfi -i testsrc2=size=320x240:rate=10 \
        -f lavfi -i sine=frequency=440:sample_rate=48000 -t 18 \
        -c:v libx264 -threads 1 -preset ultrafast -g 20 -c:a aac clip.mp4
      ${ffmpeg} -loglevel error -i clip.mp4 -c copy -f hls -hls_time 2 -hls_list_size 0 clip.m3u8
    '';
    gatewayId = "777777777777";
    origin = "source.example.test";
    publicAddress = "93.184.216.34";
    rotated = builtins.hashString "sha256" "next-ingress-key";
  in {
    checks.livekit-ingress = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ingress,
      ...
    }: let
      inherit (ingress) ingestId psk value;
      web = meshFixture.instances.beta.address;
      rtmp = "rtmp://127.0.0.1:1935/live";
      settings = nodes.beta.system.services.ingest.idr.livekit-ingress.settings;
    in {
      name = "livekit-ingress";
      imports = [(import ./fixture.nix {inherit top;})];
      nodes = lib.mkMerge [
        {
          alpha = {
            networking.interfaces.eth1.ipv4.routes = [
              {
                address = publicAddress;
                prefixLength = 32;
                via = web;
              }
            ];
            idr.network.dns.nameservers = [web];
            system.services.media.idr.livekit.settings.ingress.rtmp_base_url = rtmp;
            specialisation.rotated.configuration.system.services.media.idr.livekit.clients.ingest.apiSecret = value rotated;
            system.services.edge = {
              imports = [
                top.self.modules.service.envoy
                nodes.beta.system.services.ingest.idr.envoy.gateways.edge.module
              ];
              idr.mesh.id = gatewayId;
              idr.forwardProxy.enable = true;
              idr.envoy = {
                # A registered worker may be too busy to accept new streams.
                # Use its HTTP admission probe on the alternate port.
                resources.clusters = [
                  {
                    name = "rtmp";
                    type = "STRICT_DNS";
                    dns_lookup_family = "V6_ONLY";
                    common_lb_config.healthy_panic_threshold.value = 0;
                    health_checks = [
                      {
                        timeout = "2s";
                        interval = "5s";
                        no_traffic_interval = "5s";
                        unhealthy_threshold = 1;
                        healthy_threshold = 1;
                        http_health_check.path = "/availability";
                      }
                    ];
                    load_assignment = {
                      cluster_name = "rtmp";
                      endpoints = [
                        {
                          lb_endpoints = [
                            {
                              endpoint = {
                                address.socket_address = {
                                  address = "${ingestId}.mesh";
                                  port_value = settings.rtmp_port;
                                };
                                health_check_config.port_value = settings.health_port;
                              };
                            }
                          ];
                        }
                      ];
                    };
                  }
                ];
                resources.listeners = [
                  {
                    name = "rtmp";
                    address.socket_address = {
                      address = "127.0.0.1";
                      port_value = 1935;
                    };
                    filter_chains = [
                      {
                        name = "encoder";
                        filter_chain_match.direct_source_prefix_ranges = [
                          {
                            address_prefix = "127.0.0.1";
                            prefix_len = 32;
                          }
                        ];
                        filters = [
                          {
                            name = "envoy.filters.network.tcp_proxy";
                            typed_config = {
                              "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                              stat_prefix = "rtmp";
                              cluster = "rtmp";
                            };
                          }
                        ];
                      }
                    ];
                  }
                ];
              };
            };
          };
          beta = {
            networking = {
              interfaces.eth1.ipv4.addresses = [
                {
                  address = publicAddress;
                  prefixLength = 32;
                }
              ];
              firewall.allowedTCPPorts = [53 80];
              firewall.allowedUDPPorts = [53];
            };
            services.dnsmasq = {
              enable = true;
              resolveLocalQueries = false;
              settings = {
                no-resolv = true;
                listen-address = web;
                bind-dynamic = true;
                address = "/example.test/${publicAddress}";
              };
            };
            services.nginx = {
              enable = true;
              virtualHosts."${origin}" = {
                root = clip;
                # Ingress drops samples until it joins the room. Pace the
                # two-second segments so a fast LAN cannot exhaust the clip first.
                extraConfig = ''
                  access_log /var/log/nginx/pulls.log;
                  limit_rate 64k;
                '';
              };
            };
          };
        }
        (lib.genAttrs ["beta" "gamma"] (_: {
          system.services.ingest = {config, ...}: {
            imports = [top.self.modules.service.envoy-gateways];
            idr.mesh.peers.${gatewayId}.inbound = {
              rtmp = {
                proto = "tcp";
                port = settings.rtmp_port;
              };
              availability = {
                proto = "tcp";
                port = settings.health_port;
              };
            };
            idr.envoy.gateways.edge = {
              id = gatewayId;
              inherit psk;
              egress.listeners = [];
              egress.forwardProxy = {
                hostnames = [origin];
                allowHttp = true;
                tls = false;
              };
            };
            idr.livekit-ingress.settings.url_pull_proxy = config.idr.envoy.gateways.edge.egress.forwardProxy.url;
          };
          specialisation.rotated.configuration.system.services.ingest.idr.secrets.livekit-ingest = lib.mkForce (value rotated);
        }))
      ];
      testScript = ''
        ${meshFixture.script}
        ${ingress.script}
        from datetime import timedelta

        deploy = "/run/booted-system/specialisation/rotated/bin/switch-to-configuration test"
        metrics = ingest_ns + "curl -gfsS 'http://[::1]:6790/metrics'"
        busy = metrics + """ | grep '^livekit_ingress_requests{.*type="rtmp".* 1$'"""
        invocation = "systemctl show -P InvocationID ingest"

        def ready(count):
            alpha.wait_until_succeeds(
                "curl -fsS --unix-socket /run/idr-envoy-edge/admin http://localhost/stats "
                + f"| grep -Fx 'cluster.rtmp.membership_healthy: {count}'", timeout=60
            )

        def create(room, **options):
            return rpc("CreateIngress", {
                "name": room, "room_name": room, "participant_identity": "encoder",
                "video": {"options": {"frame_rate": 10, "layers": [
                    {"quality": "HIGH", "width": 320, "height": 240, "bitrate": 250000},
                ]}},
                **options,
            })

        def publish(stream, unit):
            assert stream["url"] == "${rtmp}" and stream["reusable"]
            alpha.succeed(
                f"systemd-run --unit={unit} --property=NetworkNamespacePath=/run/idr-mesh-netns/edge/namespace "
                f"${ffmpeg} -loglevel error -re -stream_loop -1 -i ${clip}/clip.mp4 -c copy "
                f"-f flv {stream['url']}/{stream['stream_key']}"
            )

        def receiving(room):
            for kind in ["audio", "video"]:
                subscribed(room, "encoder", kind)

        def finished(stream, status):
            def done(_):
                info = rpc("ListIngress", {"ingress_id": stream["ingress_id"]})["items"][0]
                return info["state"]["status"] == status
            retry(done, timeout=timedelta(seconds=45))

        def flowing():
            def packets():
                return int(alpha.succeed(
                    media_ns + "curl -gfsS 'http://[::1]:6789/metrics' "
                    + """| awk '/^livekit_packet_total\\{.*direction="outgoing"/ {n += $NF} END {print n+0}'"""
                ))
            before = packets()
            retry(lambda _: packets() > before + 60, timeout=timedelta(seconds=20))

        start()
        alpha.wait_for_unit("edge.service")
        ready(2)

        with subtest("HLS playlist and segments reach a worker through its restricted forward proxy"):
            beta.wait_for_unit("nginx.service")
            beta.wait_for_unit("dnsmasq.service")
            proxy = "http://${gatewayId}.mesh:3128"
            gamma.wait_until_succeeds(inside(f"curl -fsS -x {proxy} http://${origin}/clip.m3u8", "ingest"), timeout=45)
            gamma.succeed(inside(f"curl -s -o /dev/null -w '%{{http_code}}' -x {proxy} http://blocked.example.test/ | grep -x 403", "ingest"))
            watch("pull")
            signature = "private-url-query"
            pull = create("pull", input_type="URL_INPUT", url=f"http://${origin}/clip.m3u8?signature={signature}")
            receiving("pull")
            flowing()
            beta.succeed("grep -F 'GET /clip0.ts' /var/log/nginx/pulls.log")
            finished(pull, "ENDPOINT_COMPLETE")
            alpha.succeed("systemctl stop listen-pull")

        with subtest("even a failed URL pull keeps the signature out of the worker journal"):
            rejected = "another-private-query"
            missing = create("missing", input_type="URL_INPUT", url=f"http://${origin}/missing.mp4?signature={rejected}")
            finished(missing, "ENDPOINT_ERROR")
            beta.succeed("grep 'GET /missing.mp4.* 404 ' /var/log/nginx/pulls.log")
            check_logs(signature, rejected)

        with subtest("a server-side rotation keeps RTMP working on the previous key"):
            marker = inside("jq -er .value.keys.ingest /run/idr-mesh/shared/${ingress.mediaId}/livekit-keys.json", "ingest")
            old = beta.succeed(marker).strip()
            alpha.succeed(deploy)
            beta.wait_until_succeeds(f"test $({marker}) != {old}", timeout=60)
            new = beta.succeed(marker).strip()
            watch("studio")
            first = create("studio", input_type="RTMP_INPUT")
            publish(first, "primary")
            receiving("studio")
            holder, peer = (beta, gamma) if beta.execute(busy)[0] == 0 else (gamma, beta)
            holder.succeed(busy)
            peer.fail(busy)

        with subtest("the busy worker drains without interrupting media and its peer admits a new stream"):
            before = holder.succeed(invocation).strip()
            holder.succeed("systemd-run --unit=rotate " + deploy)
            holder.wait_until_succeeds(f"journalctl _SYSTEMD_INVOCATION_ID={before} --grep 'finishing all ingress'", timeout=60)
            ready(1)
            assert holder.succeed(invocation).strip() == before
            holder.succeed(ingest_ns + "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8081/availability | grep -x 503")
            flowing()
            watch("stage")
            second = create("stage", input_type="RTMP_INPUT")
            publish(second, "secondary")
            receiving("stage")
            peer.succeed(busy)
            peer.succeed(metrics + """ | grep '^livekit_ingress_publish_status{.*status="success".*type="rtmp".* 1$'""")
            holder.succeed(busy)
            alpha.succeed("systemctl stop primary listen-studio")
            holder.wait_until_succeeds(
                f"test $({invocation}) != {before} && jq -e .ready /run/idr-mesh-readiness/ingest/status.json", timeout=60
            )
            holder.wait_until_succeeds(
                inside(f"jq -e '.api_key == \"{new}\"' /run/idr-livekit-ingress-ingest/ingress.json", "ingest"),
                timeout=30,
            )
            ready(2)
            check_logs(first["stream_key"], second["stream_key"])

        with subtest("a publisher reconnects with its original stream key after the worker crashes"):
            peer.crash()
            ready(1)
            alpha.wait_until_fails(api + "room participants list stage | grep encoder", timeout=60)
            publish(second, "reconnected")
            holder.wait_until_succeeds(busy, timeout=30)
            alpha.wait_until_succeeds(api + "room participants list stage | grep 'encoder (ACTIVE).*tracks: 2'", timeout=30)
            flowing()
            alpha.succeed("systemctl stop reconnected listen-stage")

        with subtest("the server keeps the signed URL private when all workers are unavailable"):
            holder.succeed("systemctl stop ingest")
            ready(0)
            token = "unavailable-worker-query"
            rpc("CreateIngress", {
                "input_type": "URL_INPUT", "room_name": "offline", "participant_identity": "encoder",
                "url": f"http://${origin}/clip.mp4?signature={token}",
            }, expected=503)
            alpha.fail(f"journalctl -u media --grep {token}")
      '';
    });
  };
}
