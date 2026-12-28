top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    sipp = lib.getExe pkgsLinux.sipp;
    lk = lib.getExe pkgsLinux.livekit-cli;
    hosts = {
      alpha.address = "2001:db8:1::1";
      beta.address = "2001:db8:1::2";
    };
    voiceId = "444444444444";
    gatewayId = "555555555555";
    # LiveKit as the application: its server, its SIP service, and the
    # credentials of its API.
    livekit-sip = top.self.packages.${pkgsLinux.stdenv.hostPlatform.system}.livekit-sip;
    apiKey = "gateway-test";
    apiSecret = "secretsecretsecretsecretsecretsecret";
    livekitServer = pkgsLinux.writeText "livekit.yaml" (builtins.toJSON {
      port = 7880;
      bind_addresses = ["127.0.0.1"];
      rtc = {
        tcp_port = 7881;
        port_range_start = 50000;
        port_range_end = 50100;
        use_external_ip = false;
        # The workload's IPv4 placeholder, where participants in the workload
        # reach the server's media.
        node_ip = "192.0.0.8";
      };
      redis.address = "127.0.0.1:6379";
      keys.${apiKey} = apiSecret;
    });
    livekitSip = pkgsLinux.writeText "sip.yaml" (builtins.toJSON {
      api_key = apiKey;
      api_secret = apiSecret;
      ws_url = "ws://127.0.0.1:7880";
      redis.address = "127.0.0.1:6379";
      sip_port = 5060;
      rtp_port = "10000-10100";
      health_port = 8080;
      use_external_ip = false;
      # Calls end by their BYE, not because their media stops.
      media_timeout = "5m";
    });
    # What a participant of the room publishes, which LiveKit plays into its
    # calls.
    tone = pkgsLinux.runCommand "tone.ogg" {nativeBuildInputs = [pkgsLinux.ffmpeg-headless];} ''
      ffmpeg -loglevel error -f lavfi -i sine=frequency=440:duration=1800 -c:a libopus -frame_duration 20 -page_duration 20000 tone.ogg
      mv tone.ogg $out
    '';
    # baresip as a browser: over secure WebSocket, from the page that the
    # gateway allows.
    browserPkgs = pkgsLinux.appendOverlays [
      (_: prev: {
        libre = prev.libre.overrideAttrs (old: {
          postPatch =
            (old.postPatch or "")
            + ''
              substituteInPlace src/sip/transp.c --replace-fail '"Sec-WebSocket-Protocol: sip\r\n"' '"Origin: https://phone.example.test\r\nSec-WebSocket-Protocol: sip\r\n"'
            '';
        });
      })
    ];
    baresipDir = import ./baresip.nix {pkgs = pkgsLinux;};
    phones = {
      # The gateway as the outbound proxy, as phones often have it.
      phone = baresipDir {
        listen = "[${hosts.alpha.address}]:5062";
        account = "<sip:phone@sip.example.test>;auth_pass=phone-secret;outbound=\"sip:[${hosts.beta.address}]:5060\";regint=600;answermode=auto";
        control = 5556;
      };
      # Over TCP, whose connection one Kamailio of the gateway holds.
      tcp-phone = baresipDir {
        listen = "[${hosts.alpha.address}]:5066";
        account = "<sip:tcpphone@sip.example.test;transport=tcp>;auth_pass=tcp-secret;outbound=\"sip:[${hosts.beta.address}]:5060;transport=tcp\";regint=600;answermode=auto";
        control = 5558;
      };
      # Over TLS, which checks the gateway's certificate for its name.
      secure-phone = baresipDir {
        listen = "[${hosts.alpha.address}]:5064";
        account = "<sip:secure@sip.example.test;transport=tls>;auth_pass=secure-secret;outbound=\"sip:vault.example.test:5061;transport=tls\";regint=0;answermode=auto";
        control = 5557;
        extra = "sip_cafile ${../../envoy/checks/fixtures/ca.pem}\nsip_verify_server yes";
      };
      # Media encrypted, with SRTP keys in the SDP and with DTLS-SRTP.
      sdes-phone = baresipDir {
        listen = "[${hosts.alpha.address}]:5068";
        account = "<sip:sdes@srtp.example.test>;outbound=\"sip:[${hosts.beta.address}]:5060\";regint=0;mediaenc=srtp-mand;answermode=auto";
        control = 5559;
        extra = "module srtp.so";
      };
      dtls-phone = baresipDir {
        listen = "[${hosts.alpha.address}]:5070";
        account = "<sip:dtls@srtp.example.test>;outbound=\"sip:[${hosts.beta.address}]:5060\";regint=0;mediaenc=dtls_srtp;answermode=auto";
        control = 5560;
        extra = "module dtls_srtp.so";
      };
      # A browser's media: ICE, DTLS-SRTP and RTCP on the same port.
      browser = baresipDir {
        listen = "[${hosts.alpha.address}]:5072";
        account = "<sip:browser@web.example.test;transport=wss>;auth_pass=browser-secret;outbound=\"sip:vault.example.test:8443;transport=wss\";medianat=ice;mediaenc=dtls_srtp;rtcp_mux=yes;regint=600;answermode=auto";
        control = 5561;
        package = browserPkgs.baresip;
        extra = "sip_transports udp,wss\nmodule ice.so\nmodule dtls_srtp.so";
      };
    };
    # An OpenID provider's keys, served over HTTPS from alpha with a
    # certificate of its own CA, which providers over TLS present too, and its
    # token for the user oidcuser; and the same token signed with another key.
    issuer = "https://192.168.1.1:8444";
    oidc = pkgsLinux.runCommand "oidc-fixture" {nativeBuildInputs = [pkgsLinux.openssl pkgsLinux.xxd];} ''
      mkdir -p $out/www/.well-known
      openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out $out/ca.pem -days 36500 -subj /CN=idp-ca -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign
      openssl req -newkey rsa:2048 -nodes -keyout idp.key -out idp.csr -subj /CN=192.168.1.1
      printf 'subjectAltName=IP:192.168.1.1' > extensions
      openssl x509 -req -in idp.csr -CA $out/ca.pem -CAkey ca.key -CAcreateserial -out idp.crt -days 36500 -extfile extensions
      cat idp.crt idp.key > $out/idp.pem
      # A certificate of the same CA for another host, which a provider at
      # alpha's address must not present.
      openssl req -newkey rsa:2048 -nodes -keyout impostor.key -out impostor.csr -subj /CN=impostor.test
      printf 'subjectAltName=DNS:impostor.test' > impostor-extensions
      openssl x509 -req -in impostor.csr -CA $out/ca.pem -CAkey ca.key -CAcreateserial -out impostor.crt -days 36500 -extfile impostor-extensions
      cat impostor.crt impostor.key > $out/impostor.pem
      openssl genrsa -out key.pem 2048
      openssl genrsa -out other.pem 2048
      b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
      n=$(openssl rsa -in key.pem -noout -modulus | cut -d= -f2 | xxd -r -p | b64url)
      printf '{"keys":[{"kty":"RSA","use":"sig","alg":"RS256","kid":"test","n":"%s","e":"AQAB"}]}' "$n" > $out/www/jwks.json
      printf '{"issuer":"${issuer}","jwks_uri":"${issuer}/jwks.json"}' > $out/www/.well-known/openid-configuration
      header=$(printf '{"alg":"RS256","kid":"test","typ":"JWT"}' | b64url)
      claims=$(printf '{"iss":"${issuer}","aud":["account","sip-gateway"],"exp":4102444800,"sip_identity":"oidcuser"}' | b64url)
      signature=$(printf '%s.%s' "$header" "$claims" | openssl dgst -sha256 -sign key.pem | b64url)
      printf '%s.%s.%s' "$header" "$claims" "$signature" > $out/token
      forged=$(printf '%s.%s' "$header" "$claims" | openssl dgst -sha256 -sign other.pem | b64url)
      printf '%s.%s.%s' "$header" "$claims" "$forged" > $out/forged
    '';
    # The OpenID provider's web server.
    idp = pkgsLinux.writeText "idp.py" ''
      import functools, http.server, ssl
      handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory="${oidc}/www")
      server = http.server.ThreadingHTTPServer(("192.168.1.1", 8444), handler)
      context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
      context.load_cert_chain("${oidc}/idp.pem")
      server.socket = context.wrap_socket(server.socket, server_side=True)
      server.serve_forever()
    '';
    # An application's call to [service]@[domain], as the provider's.
    appCalls = builtins.replaceStrings ["INVITE sip:[service]@[remote_ip]:[remote_port]" "To: <sip:[to]@[remote_ip]:[remote_port]>"] ["INVITE sip:[service]@[domain]" "To: <sip:[service]@[domain]>"] (builtins.readFile ./provider-uac.xml);
    appUac = pkgsLinux.writeText "app-uac.xml" appCalls;
    # The application's call in A-law, which the provider does not speak.
    appAlaw = pkgsLinux.writeText "app-alaw.xml" (builtins.replaceStrings ["RTP/AVP 0 101" "a=rtpmap:0 PCMU/8000"] ["RTP/AVP 8 101" "a=rtpmap:8 PCMA/8000"] appCalls);
    # A provider behind NAT. After sending Ringing it reads the test's FIFO,
    # so the driver controls when its answer with a private Contact is sent.
    slowProvider = pkgsLinux.writeText "provider-slow.xml" (builtins.replaceStrings ["Contact: <sip:provider@[local_ip]:[local_port]>" ''<label id="answer" />''] [
      "Contact: <sip:provider@10.99.0.1:5070>"
      ''
        <label id="answer" />
        <send>
          <![CDATA[
            SIP/2.0 180 Ringing
            [last_Via:]
            [last_From:]
            [last_To:];tag=[pid]SIPpTag02[call_number]
            [last_Call-ID:]
            [last_CSeq:]
            [last_Record-Route:]
            Contact: <sip:provider@[local_ip]:[local_port]>
            Content-Length: 0
          ]]>
        </send>
        <nop>
          <action>
            <log message="[file name=/run/slow-provider-answer]" />
          </action>
        </nop>
      ''
    ] (builtins.readFile ./provider-uas.xml));
    # Whether a SIPp trace on stdin has a received message with both texts,
    # status and cseq.
    receivedReply = pkgsLinux.writeText "received-reply.awk" ''
      function check() { if (block ~ /message received/ && index(block, status) && index(block, cseq)) found = 1 }
      /^-+ / { check(); block = "" }
      { block = block $0 "\n" }
      END { check(); exit !found }
    '';
    # A registration with a token, accepted or challenged.
    bearerRefused = pkgsLinux.writeText "bearer-refused.xml" (builtins.replaceStrings [''<recv response="200" />''] [''<recv response="401" />''] (builtins.readFile ./bearer.xml));
    # A browser's registration over WebSocket (RFC 7118).
    browserRegister = pkgsLinux.writeText "register" (builtins.replaceStrings ["\n"] ["\r\n"] ''
      REGISTER sip:web.example.test SIP/2.0
      Via: SIP/2.0/WSS df7jal23ls0d.invalid;branch=z9hG4bK56sdasks
      Max-Forwards: 70
      From: <sip:browser@web.example.test>;tag=5lfqk
      To: <sip:browser@web.example.test>
      Call-ID: wsregister1
      CSeq: 1 REGISTER
      Contact: <sip:browser@df7jal23ls0d.invalid;transport=ws>
      Expires: 300
      Content-Length: 0

    '');
    # What the gateway's own alerts make of a tenant's series, tested while
    # the gateway's machine is built.
    alertTests = let
      series = name: labels: values: {
        series = "${name}{${lib.concatStringsSep ", " (lib.mapAttrsToList (label: value: "${label}=${builtins.toJSON value}") labels)}}";
        inherit values;
      };
      mesh = machine: {
        source = "idr-mesh";
        inherit machine;
        workload = "gateway";
        service = gatewayId;
      };
      own = machine: {
        source = "gateway";
        inherit machine;
        gateway = "gateway";
      };
      registration = machine: account:
        own machine
        // {
          inherit account;
          registrar = "provider.test/udp";
        };
    in [
      {
        interval = "1m";
        input_series = [
          # m1 and m4 report, m2 does not, and m3 is a standby.
          (series "idr_mesh_workload_active" (mesh "m1") "1x20")
          (series "idr_mesh_workload_active" (mesh "m2") "1x20")
          (series "idr_mesh_workload_active" (mesh "m3") "0x20")
          (series "idr_mesh_workload_active" (mesh "m4") "1x20")
          # On m5, another service's workload of the gateway's name.
          (series "idr_mesh_workload_active" (mesh "m5" // {service = "cccccccccccc";}) "1x20")
          (series "idr_sip_up" (own "m1") "1x20")
          (series "idr_sip_up" (own "m4") "1x20")
          # One account is registered by one of the instances, the other by none.
          (series "idr_sip_registration_registered" (registration "m1" "shared@provider.test") "0x20")
          (series "idr_sip_registration_registered" (registration "m4" "shared@provider.test") "1x20")
          (series "idr_sip_registration_registered" (registration "m1" "lost@provider.test") "0x20")
          (series "idr_sip_registration_registered" (registration "m4" "lost@provider.test") "0x20")
        ];
        alert_rule_test = [
          {
            eval_time = "15m";
            alertname = "IdrSipMetricsMissing";
            exp_alerts = [
              {
                exp_labels = mesh "m2" // {source = "gateway";};
                exp_annotations.summary = "The SIP gateway gateway runs on m2, but its metrics do not arrive.";
              }
            ];
          }
          {
            eval_time = "15m";
            alertname = "IdrSipNotRegistered";
            exp_alerts = [
              {
                exp_labels = {
                  source = "gateway";
                  account = "lost@provider.test";
                  registrar = "provider.test/udp";
                };
                exp_annotations.summary = "No instance of the SIP gateway gateway is registered as lost@provider.test at provider.test/udp.";
              }
            ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          # m1 never deleted records, m2 at 4000 seconds.
          (series "idr_sip_records_deleted_time_seconds" (own "m1") "0x180")
          (series "idr_sip_records_deleted_total" (own "m1") "0x180")
          (series "idr_sip_records_deleted_time_seconds" (own "m2") "0x66 4000x114")
          (series "idr_sip_records_deleted_total" (own "m2") "0x66 1x114")
        ];
        alert_rule_test = [
          {
            eval_time = "2h";
            alertname = "IdrSipRecordsDeleted";
            exp_alerts = [
              {
                exp_labels = own "m2";
                exp_annotations.summary = "The SIP gateway gateway on m2 deleted records to keep its filesystem free, possibly before upload.";
              }
            ];
          }
          {
            eval_time = "3h";
            alertname = "IdrSipRecordsDeleted";
            exp_alerts = [];
          }
        ];
      }
    ];
    # The checks of a gateway with LiveKit: in two halves, of which `main` says
    # which one.
    gatewayCheck = name: main:
      pkgs.testers.runNixOSTest ({meshFixture, ...}: let
        # The gateway, which both machines run; alpha only for a while.
        gateway = nodes: {
          imports = [
            top.self.modules.service.sip-gateway
            nodes.alpha.system.services.voice.idr.sip.gateways.main.module
          ];
          idr.mesh.id = gatewayId;
          systemd.service.wantedBy = lib.mkOverride 900 [];
          idr.sip.gateway.tls.certificates.tls-vault = ../../envoy/checks/fixtures/vault-first.enc.json;
          idr.sip.gateway.tls.serverProfiles."impostor.test" = {
            certificate.path = "${oidc}/impostor.pem";
            private_key.path = "${oidc}/impostor.pem";
            ca_list.path = "${oidc}/ca.pem";
            verify_certificate = true;
            require_certificate = true;
          };
          idr.sip.gateway.wss.port = 8443;
          idr.sip.gateway.replicas.psk.exec = "printf %s ${meshFixture.psk}";
        };
        voiceUnit = {
          wantedBy = lib.mkOverride 900 [];
          serviceConfig = {
            DynamicUser = true;
            Restart = "always";
            RestartSec = 2;
          };
        };
        livekitUnit = {
          imports = [voiceUnit];
          # Both LiveKit processes enumerate interfaces before serving.
          serviceConfig.RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
        };
      in {
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        inherit name;

        defaults = {
          environment.systemPackages = [pkgsLinux.baresip pkgsLinux.jq pkgsLinux.websocat pkgsLinux.sipp pkgsLinux.tcpdump pkgsLinux.netcat-openbsd pkgsLinux.curl top.self.packages.${pkgsLinux.stdenv.hostPlatform.system}.kamailio];
          networking.firewall.filterForward = true;
        };

        nodes = lib.mkMerge [
          (lib.mapAttrs (_: host: {
              networking.interfaces.eth1.ipv6.addresses = [
                {
                  inherit (host) address;
                  prefixLength = 64;
                }
              ];
            })
            hosts)
          {
            # LiveKit in the mesh, and outside the mesh phones, a browser and
            # providers.
            alpha = {nodes, ...}: {
              virtualisation.memorySize = lib.mkForce 2048;
              virtualisation.cores = lib.mkForce 4;
              networking.firewall.trustedInterfaces = ["eth1"];
              # For phones that check the gateway's certificate; LiveKit, on the same
              # host, finds the client domains on the mesh.
              networking.hosts.${hosts.beta.address} = ["vault.example.test"];
              # Another instance of the gateway, which beta's phones are not
              # registered with.
              system.services.gateway = gateway nodes;
              idr.mesh.publicAddresses = [hosts.alpha.address "192.168.1.1"];
              idr.network.dns.nameservers = [hosts.alpha.address];
              security.pki.certificateFiles = ["${oidc}/ca.pem"];
              system.services.voice = {
                imports = [top.self.modules.service.sip];
                idr.mesh.id = voiceId;
                # The stand-ins also send SIP from other ports than the application's,
                # where the gateway's later answers reach them.
                idr.mesh.firewall.input = "udp dport 5062-5099 accept";
                # The stand-ins' media ports: those of sipp, LiveKit and baresip.
                idr.sip.mediaPorts = {
                  from = 6000;
                  to = 40999;
                };
                idr.mesh.ipv4Placeholder = true;
                idr.mesh.units = ["server" "redis"];
                # A-law only, which the provider does not speak.
                idr.sip.codecs = ["PCMA"];
                # LiveKit challenges the gateway's calls.
                idr.sip.authentication = {
                  username = "gateway";
                  password.exec = "printf %s app-secret";
                };
                idr.sip.health.port = 8080;
                idr.sip.gateways.main = {
                  id = gatewayId;
                  psk.exec = "printf %s ${meshFixture.psk}";
                  trunks.provider = {
                    host = "192.168.1.1";
                    port = 5070;
                    domain = "provider.test";
                    codecs = ["PCMU"];
                    numbers = ["+4930111"];
                    sources = ["192.168.1.1/32"];
                    authentication = {
                      username = "gateway-account";
                      password.exec = "printf %s trunk-secret";
                      realm = "provider.test";
                    };
                  };
                  # Providers over TLS: one with a certificate for its address,
                  # and one with a certificate for another host.
                  trunks.secure = {
                    host = "192.168.1.1";
                    port = 5091;
                    transport = "tls";
                    domain = "secure.test";
                    direction = "outbound";
                    sources = ["192.168.1.1/32"];
                  };
                  trunks.impostor = {
                    host = "192.168.1.1";
                    port = 5092;
                    transport = "tls";
                    domain = "impostor.test";
                    direction = "outbound";
                    sources = ["192.168.1.1/32"];
                  };
                  # Registrars over TLS, likewise.
                  trunks.secureRegistrar = {
                    sources = "auto";
                    host = "192.168.1.1";
                    port = 5094;
                    transport = "tls";
                    domain = "secure-registrar.test";
                    direction = "inbound";
                    numbers = ["+4930333"];
                    registration.authentication = {
                      username = "gateway-reg";
                      password.exec = "printf %s reg-secret";
                    };
                  };
                  trunks.impostorRegistrar = {
                    sources = "auto";
                    host = "192.168.1.1";
                    port = 5095;
                    transport = "tls";
                    domain = "impostor-registrar.test";
                    direction = "inbound";
                    numbers = ["+4930444"];
                    registration.authentication = {
                      username = "gateway-reg";
                      password.exec = "printf %s reg-secret";
                    };
                  };
                  # A provider that sends calls to the address that the gateway
                  # registers.
                  trunks.registered = {
                    host = "192.168.1.1";
                    port = 5080;
                    domain = "registrar.test";
                    direction = "inbound";
                    numbers = ["+4930222"];
                    registration.authentication = {
                      username = "gateway-reg";
                      password.exec = "printf %s reg-secret";
                    };
                  };
                  clients.phones = {
                    domain = "sip.example.test";
                    sources = top.idr-lib.allNetworks;
                    users = ["1001"];
                    authentication.users.phone.password.exec = "printf %s phone-secret";
                    authentication.users.phone.numbers = ["2001"];
                    authentication.users.secure.password.exec = "printf %s secure-secret";
                    authentication.users.tcpphone.password.exec = "printf %s tcp-secret";
                    authentication.oidc = {
                      issuer = "${issuer}";
                      audience = "sip-gateway";
                    };
                  };
                  # Phones whose media is encrypted.
                  clients.srtp = {
                    domain = "srtp.example.test";
                    sources = top.idr-lib.allNetworks;
                    users = ["1001"];
                    mediaEncryption = ["sdes" "dtls"];
                  };
                  # Browsers, from one page only.
                  clients.browsers = {
                    domain = "web.example.test";
                    sources = top.idr-lib.allNetworks;
                    transports = ["wss"];
                    origins = ["https://phone.example.test"];
                    mediaEncryption = ["dtls"];
                    authentication.users.browser.password.exec = "printf %s browser-secret";
                  };
                };
                process.argv = [(lib.getExe livekit-sip) "--config" livekitSip];
                systemd.service = {
                  imports = [livekitUnit];
                  wants = ["voice-server.service" "voice-redis.service"];
                  after = ["voice-server.service"];
                };
                systemd.services.server = {
                  imports = [livekitUnit];
                  serviceConfig.ExecStart = "${lib.getExe' pkgsLinux.livekit "livekit-server"} --config ${livekitServer}";
                };
                systemd.services.redis = {
                  imports = [voiceUnit];
                  serviceConfig.ExecStart = "${lib.getExe' pkgsLinux.valkey "redis-server"} --bind 127.0.0.1 --port 6379 --save '' --appendonly no";
                };
              };
              systemd.services =
                lib.mapAttrs (name: config: {
                  serviceConfig.ExecStart = "${lib.getExe (
                    if name == "browser"
                    then browserPkgs.baresip
                    else pkgsLinux.baresip
                  )} -f ${config}";
                  serviceConfig.WorkingDirectory = "/tmp";
                })
                phones
                // {
                  idp.serviceConfig.ExecStart = "${lib.getExe pkgsLinux.python3} ${idp}";
                };
            };
            # The gateway, published on both families.
            beta = {nodes, ...}: {
              idr.mesh.publicAddresses = lib.mkForce [hosts.beta.address "192.168.1.2"];
              imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
              security.pki.certificateFiles = ["${oidc}/ca.pem"];
              idr.network.dns.nameservers = [hosts.alpha.address];
              system.services.gateway = {
                imports = [(gateway nodes)];
                idr.dataDirs = lib.optionalAttrs main {default.path = "/var/lib/sip-registrations";};
                idr.telemetry.alerts.idr-sip.tests = alertTests;
              };
              # Other media ports, clear of the mesh's, which a new rtpengine
              # takes the calls over to.
              specialisation.media.configuration.system.services.gateway.idr.sip.gateway.mediaPorts = {
                from = 35000;
                to = 35999;
              };
              # A changed setting of Kamailio, whose replaced generation drains
              # for a while.
              specialisation.dialogs.configuration.system.services.gateway.idr.sip.gateway = {
                dialogTimeout = 86400;
                drainLimit = 40;
              };
            };
          }
        ];

        testScript =
          ''
            ${meshFixture.script}
            import json
            import re

            def count(machine, pcap, expression):
                return int(machine.succeed(f"tcpdump -r {pcap} -n '{expression}' 2>/dev/null | wc -l").strip())

            def command(machine, port, line, service=None):
                send = f"echo '{line}' | nc -u -w1 127.0.0.1 {port}"
                machine.succeed(inside(f"sh -c \"{send}\"", service) if service else send)

            def capture(machine, name, interface, service=None):
                run = f"/run/current-system/sw/bin/tcpdump -i {interface} -w /tmp/{name}.pcap udp"
                if service:
                    run = f"nsenter --net=/run/idr-mesh-netns/{service}/namespace {run}"
                machine.succeed(f"systemd-run --unit=capture-{name} {run}")
                machine.sleep(1)

            def stop_capture(machine, name):
                machine.succeed(f"systemctl stop capture-{name}")

            def established(service):
                return int(alpha.succeed(f"journalctl -u {service} | grep -c 'Call established' || true").strip())

            # The mesh prefix, as SIP messages may spell it.
            import ipaddress
            prefixes = [mesh_prefix, str(ipaddress.ip_network(f"{mesh_prefix}::/48")).split("::")[0]]

            # SIP of a capture, also in fragments, that shows no mesh address.
            def no_mesh(pcap, text):
                alpha.succeed(f"tcpdump -r {pcap} -n -A 2>/dev/null > {text}")
                alpha.succeed(f"grep -a -q INVITE {text}")
                for prefix in prefixes:
                    alpha.fail(f"grep -a -q -i '{prefix}' {text}")
                alpha.fail(f"grep -a -q ${voiceId} {text}")

            # A workload's address in a service's /96 of the mesh.
            def mesh_address(machine, service, id):
                interfaces = json.loads(machine.succeed(f"nsenter --net=/run/idr-mesh-netns/{service}/namespace ip -j -6 address show scope global"))
                network = ipaddress.ip_network(f"{mesh_prefix}:{id[0:4]}:{id[4:8]}:{id[8:12]}::/96")
                return next(a["local"] for i in interfaces for a in i["addr_info"] if ipaddress.ip_address(a["local"]) in network)

            # A DTLS-SRTP call's handshakes, of its media.
            def handshakes(service):
                return int(alpha.succeed(f"journalctl -u {service} | grep -c 'DTLS-SRTP complete (audio/RTP)' || true").strip())

            # LiveKit's API, in its workload.
            livekit = "nsenter --net=/run/idr-mesh-netns/voice/namespace ${lk} --url http://127.0.0.1:7880 --api-key ${apiKey} --api-secret ${apiSecret} "

            def in_room(identity):
                return livekit + f"room participants list lobby | grep -q '{identity}'"

            # Gone from the room, as LiveKit lists it.
            def wait_left(identity):
                def gone(_):
                    status, listed = alpha.execute(livekit + "room participants list lobby")
                    return status == 0 and identity not in listed
                retry(gone, timeout_seconds=30)

            # The BYEs that LiveKit got.
            def byes():
                return int(alpha.succeed("journalctl -u voice | grep -c 'BYE from remote' || true").strip())

            # LiveKit calls a number through one of its trunks, into the room.
            def dial(trunk, number, identity, wait=True):
                alpha.succeed(livekit + f"sip participant create --trunk {trunks[trunk]} --call {number} --room lobby --identity {identity}" + (" --wait" if wait else ""))

            def leave(identity):
                alpha.execute(livekit + f"room participants remove --room lobby --identity {identity}")

            setup_mesh()
            alpha.succeed("systemctl start voice.service idp.service")
            # The provider's registrar, which the gateway registers with from its start.
            alpha.succeed(
                "systemd-run --unit=registrar ${sipp} -sf ${./registrar.xml} -i 192.168.1.1 -p 5080"
                + " -trace_msg -message_file /tmp/registrar.log -nostdin"
            )
            for name, port, certificate in [("secure", 5094, "idp"), ("impostor", 5095, "impostor")]:
                alpha.succeed(
                    f"systemd-run --unit={name}-registrar ${sipp} -sf ${./registrar.xml} -t l1 -tls_cert ${oidc}/{certificate}.pem"
                    + f" -tls_key ${oidc}/{certificate}.pem -i 192.168.1.1 -p {port} -trace_msg -message_file /tmp/{name}-registrar.log -nostdin"
                )
            beta.succeed("systemctl start gateway.service")
            wait_registered(alpha, "voice")
            wait_registered(beta, "gateway")
            rpc = "kamcmd -s unix:/run/idr-sip-gateway/kamailio.ctl "
            beta.wait_until_succeeds(rpc + "core.uptime", timeout=120)

            # LiveKit takes calls that the gateway authenticates into a room, where a
            # participant plays a tone, and calls out through the gateway.
            alpha.wait_until_succeeds(livekit + "room list", timeout=120)
            alpha.succeed(livekit + "sip inbound create --name gateway --auth-user gateway --auth-pass app-secret")
            alpha.succeed(livekit + "sip dispatch create --name lobby --direct lobby")
            trunks = {}
            for name, address in [("phones", "sip.example.test"), ("provider", "provider.test"), ("secure", "secure.test"), ("impostor", "impostor.test")]:
                created = alpha.succeed(livekit + f"sip outbound create --name {name} --address {address} --numbers +4930999")
                trunks[name] = re.findall(r"ST_\w+", created)[0]
            alpha.succeed(
                "systemd-run --unit=bot --property=NetworkNamespacePath=/run/idr-mesh-netns/voice/namespace --setenv=HOME=/tmp"
                + " ${lk} --url ws://127.0.0.1:7880 --api-key ${apiKey} --api-secret ${apiSecret} room join --identity bot --publish ${tone} lobby"
            )
            alpha.wait_until_succeeds(in_room("bot"), timeout=60)
            # The gateway finds LiveKit healthy, by its health port.
            metrics = "/run/idr-telemetry/files/gateway/sip.prom"
            beta.wait_until_succeeds("grep -q '^idr_sip_instances_healthy{gateway=\"gateway\",application=\"${voiceId}\"} 1' /run/idr-sip-gateway/metrics.prom", timeout=90)
            # Kamailio's shared memory, with the CAs of a TLS trunk's host in each
            # process, stays clear of IdrSipKamailioMemory, at 80%.
            beta.wait_until_succeeds("grep -q '^idr_sip_kamailio_up{gateway=\"gateway\",slot=\"0\",state=\"current\"} 1' /run/idr-sip-gateway/metrics.prom && grep -q '^idr_sip_kamailio_shared_memory_used_bytes{gateway=\"gateway\",slot=\"0\",' /run/idr-sip-gateway/metrics.prom", timeout=30)
            memory = {kind: int(beta.succeed(f"grep '^idr_sip_kamailio_shared_memory_{kind}{{gateway=\"gateway\",slot=\"0\",' /run/idr-sip-gateway/metrics.prom | cut -d' ' -f2").strip()) for kind in ["bytes", "used_bytes"]}
            print(f"shared memory: {memory['used_bytes']} of {memory['bytes']}")
            assert memory["used_bytes"] < memory["bytes"] * 0.6, memory
            alpha.succeed("systemctl start phone.service tcp-phone.service")
          ''
          + lib.optionalString main ''
            with subtest("a phone calls LiveKit through the gateway, which hides the mesh and authenticates both sides"):
                capture(alpha, "public", "eth1")
                capture(alpha, "mesh", "any", "voice")
                before = byes()
                command(alpha, 5556, "/dial sip:1001@sip.example.test")
                alpha.wait_until_succeeds("journalctl -u phone | grep -q 'Call established'", timeout=30)
                alpha.wait_until_succeeds(in_room("sip_"), timeout=30)
                alpha.sleep(5)
                command(alpha, 5556, "/hangup")
                alpha.wait_until_succeeds(f"test $(journalctl -u voice | grep -c 'BYE from remote') -gt {before}", timeout=30)
                wait_left("sip_")
                stop_capture(alpha, "public")
                stop_capture(alpha, "mesh")
                counts = {
                    "gateway to phone": count(alpha, "/tmp/public.pcap", "ip6 src ${hosts.beta.address} and udp src portrange 20000-29999"),
                    "phone to gateway": count(alpha, "/tmp/public.pcap", "ip6 dst ${hosts.beta.address} and udp dst portrange 20000-29999"),
                    "gateway to LiveKit": count(alpha, "/tmp/mesh.pcap", "udp src portrange 20000-29999 and udp dst portrange 10000-10100"),
                    "LiveKit to gateway": count(alpha, "/tmp/mesh.pcap", "udp src portrange 10000-10100 and udp dst portrange 20000-29999"),
                }
                print(counts)
                for leg, packets in counts.items():
                    assert packets > 100, (leg, counts)
                # Public parties see no mesh addresses.
                no_mesh("/tmp/public.pcap", "/tmp/sip.txt")
                # The gateway authenticates the phone, answers LiveKit's challenge, and
                # tells LiveKit who calls. Over the mesh, the INVITE comes in
                # fragments.
                alpha.succeed("grep -a -q 'Proxy-Authorization: Digest username=\"phone\"' /tmp/sip.txt")
                alpha.succeed("tcpdump -r /tmp/mesh.pcap -n -A 2>/dev/null > /tmp/mesh.txt")
                alpha.succeed("grep -a -q 'P-Asserted-Identity: <sip:phone@sip.example.test>' /tmp/mesh.txt")
                alpha.succeed("grep -a -q 'Digest username=\"gateway\"' /tmp/mesh.txt")

            with subtest("LiveKit calls the phone, which registered with the gateway, by name and by number"):
                beta.succeed(rpc + "ul.dump | grep -q 'AoR: phone@'")
                capture(alpha, "outbound", "eth1")
                # LiveKit hangs up the first call, and the phone the second.
                for number in ["phone", "2001"]:
                    before = established("phone")
                    dial("phones", number, f"to-{number}")
                    alpha.wait_until_succeeds(f"test $(journalctl -u phone | grep -c 'Call established') -gt {before}", timeout=30)
                    if number == "phone":
                        leave(f"to-{number}")
                    else:
                        bye = byes()
                        command(alpha, 5556, "/hangup")
                        alpha.wait_until_succeeds(f"test $(journalctl -u voice | grep -c 'BYE from remote') -gt {bye}", timeout=30)
                    wait_left(f"to-{number}")
                    alpha.sleep(1)
                # The phone saw LiveKit's number at the phones' domain.
                alpha.succeed("test $(journalctl -u phone | grep -cF 'answering call on line 1 from sip:+4930999@sip.example.test with 200') -eq 2")
                stop_capture(alpha, "outbound")
                no_mesh("/tmp/outbound.pcap", "/tmp/outbound.txt")
                # Nor LiveKit's IPv4 placeholder.
                alpha.fail("grep -a -q -F '192.0.0.8' /tmp/outbound.txt")

            with subtest("phones call over TCP and TLS, with SDES and DTLS-SRTP, and a browser over WebSocket"):
                alpha.succeed("systemctl start secure-phone.service sdes-phone.service dtls-phone.service browser.service")
                beta.wait_until_succeeds(rpc + "ul.dump | grep -q 'AoR: browser@'", timeout=30)
                for service, control, uri in [
                    ("tcp-phone", 5558, "sip:1001@sip.example.test"),
                    ("secure-phone", 5557, "sip:1001@sip.example.test"),
                    ("sdes-phone", 5559, "sip:1001@srtp.example.test"),
                    ("dtls-phone", 5560, "sip:1001@srtp.example.test"),
                    ("browser", 5561, "sip:1001@web.example.test"),
                ]:
                    capture(alpha, "phones", "eth1")
                    capture(alpha, "phones-mesh", "any", "voice")
                    before = handshakes(service)
                    command(alpha, control, f"/dial {uri}")
                    alpha.wait_until_succeeds(f"journalctl -u {service} | grep -q 'Call established'", timeout=30)
                    if service in ("dtls-phone", "browser"):
                        alpha.wait_until_succeeds(f"test $(journalctl -u {service} | grep -c 'DTLS-SRTP complete (audio/RTP)') -gt {before}", timeout=30)
                    alpha.sleep(3)
                    command(alpha, control, "/hangup")
                    wait_left("sip_")
                    stop_capture(alpha, "phones")
                    stop_capture(alpha, "phones-mesh")
                    # Both ways on the public side, and what the gateway decrypted on to
                    # LiveKit.
                    media = {
                        "to the phone": count(alpha, "/tmp/phones.pcap", "ip6 src ${hosts.beta.address} and udp src portrange 20000-29999 and udp dst portrange 40000-40999"),
                        "from the phone": count(alpha, "/tmp/phones.pcap", "ip6 dst ${hosts.beta.address} and udp dst portrange 20000-29999 and udp src portrange 40000-40999"),
                        "to LiveKit": count(alpha, "/tmp/phones-mesh.pcap", "udp src portrange 20000-29999 and udp dst portrange 10000-10100"),
                    }
                    print(service, media)
                    # A second or more each way, after DTLS handshakes too.
                    assert all(packets > 50 for packets in media.values()), (service, media)
                    # And the phone decrypted the gateway's.
                    alpha.fail(f"journalctl -u {service} | grep -q 'failed to decrypt'")

            with subtest("a named TLS server profile serves its own identity and requires a trusted client"):
                handshake = "timeout 8 ${lib.getExe pkgsLinux.openssl} s_client -connect [${hosts.beta.address}]:5061 -tls1_2 -servername impostor.test -verify_hostname impostor.test -CAfile ${oidc}/ca.pem -verify_return_error"
                alpha.fail(handshake + " </dev/null")
                alpha.succeed(handshake + " -cert ${oidc}/idp.pem -key ${oidc}/idp.pem </dev/null")
            with subtest("a phone with a token of the OpenID provider registers over TLS"):
                token = alpha.succeed("cat ${oidc}/token").strip()
                forged = alpha.succeed("cat ${oidc}/forged").strip()
                sipp = "${sipp} -i ${hosts.alpha.address} -m 1 -timeout 10 -timeout_error -nostdin"
                tls = f"{sipp} -t l1 -tls_cert ${oidc}/idp.pem -tls_key ${oidc}/idp.pem [${hosts.beta.address}]:5061"
                alpha.succeed(f"{tls} -sf ${./bearer.xml} -p 5073 -key token {token}")
                beta.succeed(rpc + "ul.dump | grep -q 'AoR: oidcuser@'")
                # A token that its provider did not sign, and a token over UDP,
                # where others may read it, get a challenge.
                alpha.succeed(f"{tls} -sf ${bearerRefused} -p 5074 -key token {forged}")
                alpha.succeed(f"{sipp} [${hosts.beta.address}]:5060 -sf ${bearerRefused} -p 5075 -key token {token}")

            with subtest("browsers on other pages get no WebSocket"):
                ws = "timeout 5 websocat -k -n --no-line --text --protocol sip wss://vault.example.test:8443/"
                alpha.succeed(f"{ws} -H 'Origin: https://phone.example.test' < ${browserRegister} > /tmp/allowed.txt 2>&1 || true")
                alpha.succeed("grep -q 'SIP/2.0 401' /tmp/allowed.txt")
                alpha.succeed(f"{ws} -H 'Origin: https://other.example.test' < ${browserRegister} > /tmp/other.txt 2>&1 || true")
                alpha.fail("grep -q 'SIP/2.0' /tmp/other.txt")
                beta.succeed("journalctl -t kamailio | grep -q 'refusing a WebSocket connection .* https://other.example.test'")

            with subtest("a provider calls a number of LiveKit over IPv4, in a codec that LiveKit does not take"):
                capture(alpha, "codec-public", "eth1")
                capture(alpha, "codec", "any", "voice")
                alpha.succeed(
                    "${sipp} -sf ${./provider-uac.xml} 192.168.1.2:5060 -s +4930111 -key to +4930111 -i 192.168.1.1 -p 5070 -mi 192.168.1.1"
                    + " -rtp_echo -m 1 -d 5000 -timeout 60 -timeout_error -trace_err -nostdin"
                )
                stop_capture(alpha, "codec-public")
                stop_capture(alpha, "codec")
                # LiveKit's tone went to the provider in μ-law, and came back in
                # A-law: the gateway converted it both ways.
                def packets(pcap, expression, codec):
                    return int(alpha.succeed(f"tcpdump -T rtp -r {pcap} -n '{expression}' 2>/dev/null | grep -c ' {codec} ' || true").strip())

                ulaw = packets("/tmp/codec-public.pcap", "dst host 192.168.1.1 and udp src portrange 20000-29999", "c0")
                alaw = packets("/tmp/codec.pcap", "udp dst portrange 10000-10100", "c8")
                assert ulaw > 50 and alaw > 50, (ulaw, alaw)

            with subtest("the gateway registers at a provider, which calls the registered address"):
                # The registration at this registrar, of several, once it holds.
                found = {}

                def registered(_):
                    for record in beta.succeed(rpc + "uac.reg_dump").split("l_uuid: ")[1:]:
                        if "auth_proxy: sip:192.168.1.1:5080" in record and re.search(r"flags: 20\b", record):
                            found["user"] = record.split()[0]
                            return True
                    return False

                retry(registered, timeout_seconds=60)
                user = found["user"]
                alpha.succeed(f"grep -q 'Contact: <sip:{user}@192.168.1.2:5060>' /tmp/registrar.log")
                # The same registered contact on the same listener from a
                # source outside this provider's addresses.
                alpha.succeed("ip address add 192.168.1.14/24 dev eth1")
                alpha.fail(
                    f"${sipp} -sf ${./provider-uac.xml} 192.168.1.2:5060 -s {user} -key to +4930222 -i 192.168.1.14 -p 5078"
                    + " -mi 192.168.1.14 -m 1 -timeout 3 -timeout_error -nostdin -trace_msg -message_file /tmp/unlisted.log"
                )
                alpha.succeed("grep -q 'message sent' /tmp/unlisted.log")
                alpha.fail("grep -q 'message received' /tmp/unlisted.log")
                alpha.succeed("ip address del 192.168.1.14/24 dev eth1")
                alpha.succeed(
                    f"${sipp} -sf ${./provider-uac.xml} 192.168.1.2:5060 -s {user} -key to +4930222 -i 192.168.1.1 -p 5071"
                    + " -mi 192.168.1.1 -rtp_echo -m 1 -d 2000 -timeout 60 -timeout_error -trace_err -nostdin"
                )
                # LiveKit got it for the account's number.
                alpha.succeed("journalctl -u voice | grep -q '\"uri\": \"sip:+4930222@'")

            with subtest("the gateway tells what it does"):
                status = "/run/idr-sip-gateway/status.json"
                beta.wait_until_succeeds(f"jq -e '.registrations | any(.held and .registered)' {status}", timeout=30)
                beta.succeed(f"jq -e '.applications[0].instances | length == 1' {status}")
                # Through root's copy for the telemetry collector.
                beta.wait_until_succeeds(
                    f"grep -q '^idr_sip_up{{gateway=\"gateway\"}} 1' {metrics}"
                    + f" && grep -q '^idr_sip_registration_registered{{.*}} 1' {metrics}"
                    + f" && grep -q '^idr_sip_instances_healthy{{gateway=\"gateway\",application=\"${voiceId}\"}} 1' {metrics}",
                    timeout=75,
                )

            with subtest("LiveKit calls out through the provider, which authenticates the gateway"):
                alpha.succeed(
                    "systemd-run --unit=provider ${sipp} -sf ${./provider-uas.xml} -i 192.168.1.1 -p 5070"
                    + " -mi 192.168.1.1 -rtp_echo -m 1 -timeout 90 -timeout_error -trace_err -nostdin -trace_msg -message_file /tmp/provider.log"
                )
                alpha.sleep(1)
                dial("provider", "+15550100", "to-provider")
                alpha.sleep(2)
                leave("to-provider")
                alpha.wait_until_fails("systemctl is-active provider", timeout=30)
                result = alpha.succeed("systemctl show provider --property=Result --value").strip()
                assert result == "success", result
                # Every request from LiveKit's number at the provider's host, and
                # none from its placeholder address.
                alpha.succeed("grep -q '^From: .*<sip:+4930999@192\\.168\\.1\\.1>' /tmp/provider.log")
                alpha.fail("grep '^From:' /tmp/provider.log | grep -v '<sip:+4930999@192\\.168\\.1\\.1>'")
                alpha.fail("grep -q -F '192.0.0.8' /tmp/provider.log")

            with subtest("a provider over TLS has a certificate for its host"):
                uas = "${sipp} -sn uas -t l1 -i 192.168.1.1 -m 1 -nostdin"
                alpha.succeed(
                    f"systemd-run --unit=secure {uas} -p 5091 -tls_cert ${oidc}/idp.pem -tls_key ${oidc}/idp.pem"
                    + " -trace_msg -message_file /tmp/secure.log"
                )
                alpha.succeed(
                    f"systemd-run --unit=impostor {uas} -p 5092 -tls_cert ${oidc}/impostor.pem -tls_key ${oidc}/impostor.pem"
                    + " -trace_msg -message_file /tmp/impostor.log"
                )
                alpha.sleep(1)
                dial("secure", "+15550101", "to-secure", wait=False)
                alpha.wait_until_succeeds("grep -q 'INVITE sip:+15550101@' /tmp/secure.log", timeout=30)
                leave("to-secure")
                dial("impostor", "+15550102", "to-impostor", wait=False)
                # Its connection failed, at the check of its certificate.
                beta.wait_until_succeeds("journalctl -t kamailio | grep -q 'src addr: 192.168.1.1:5092'", timeout=30)
                beta.succeed("journalctl -t kamailio | grep -B2 'src addr: 192.168.1.1:5092' | grep -q 'certificate verify failed'")
                alpha.fail("grep -q INVITE /tmp/impostor.log")
                leave("to-impostor")
                # Either one-call fixture may already have exited and been
                # unloaded by systemd. Both must be stopped at this point.
                alpha.succeed("systemctl stop secure impostor || ! systemctl is-active --quiet secure impostor")
                # So does the gateway's registration.
                alpha.succeed("grep -q 'REGISTER sip:' /tmp/secure-registrar.log")
                beta.succeed("journalctl -t kamailio | grep -B2 'src addr: 192.168.1.1:5095' | grep -q 'certificate verify failed'")
                alpha.fail("grep -q REGISTER /tmp/impostor-registrar.log")
          ''
          + lib.optionalString (!main) ''
            # The phones that the earlier checks of the other half leave registered.
            beta.wait_until_succeeds(rpc + "ul.dump | grep -q 'AoR: tcpphone@'", timeout=60)
            beta.wait_until_succeeds(rpc + "ul.dump | grep -q 'AoR: phone@'", timeout=60)

            with subtest("during calls, rtpengine is replaced and restarts, a deployment changes media ports and Kamailio, and another instance starts"):
                generations = "/run/idr-sip-gateway/generations.json"
                current = "/run/idr-sip-gateway-rtpengine/current.json"

                def now():
                    return float(beta.succeed("date +%s.%N"))

                # Another rtpengine carries the calls on. When it began, by the
                # capturing machine's clock.
                def replace(command):
                    replaced = beta.succeed(f"jq -e .content.pid {current}").strip()
                    started = now()
                    beta.succeed(command, timeout=180)
                    print(f"{command}: {now() - started:.2f} s")
                    # A restarted one starts after the command.
                    beta.wait_until_succeeds(f"pid=$(jq -e .content.pid {current}) && test \"$pid\" != {replaced} && kill -0 \"$pid\"", timeout=30)
                    beta.fail(f"kill -0 {replaced}")
                    alpha.sleep(3)
                    return (command, started)

                def dial_phone(service, control, uri):
                    before = established(service)
                    shaken = handshakes(service)
                    command(alpha, control, f"/dial {uri}")
                    alpha.wait_until_succeeds(f"test $(journalctl -u {service} | grep -c 'Call established') -gt {before}", timeout=30)
                    if service == "dtls-phone":
                        alpha.wait_until_succeeds(f"test $(journalctl -u {service} | grep -c 'DTLS-SRTP complete (audio/RTP)') -gt {shaken}", timeout=30)

                alpha.succeed("systemctl start dtls-phone.service sdes-phone.service")
                # At the gateway: on a busy host, the test's network holds packets
                # back for seconds.
                capture(beta, "long-public", "eth1")
                capture(beta, "long-mesh", "any", "gateway")
                calls = [("phone", 5556, "sip:1001@sip.example.test"), ("dtls-phone", 5560, "sip:1001@srtp.example.test")]
                for call in calls:
                    dial_phone(*call)
                beta.succeed(rpc + "dlg.list | grep -qw 'lifetime: 43200'")
                alpha.sleep(2)
                steps = [
                    replace("systemctl reload gateway-rtpengine"),
                    replace("systemctl restart gateway-rtpengine"),
                    replace("/run/booted-system/specialisation/media/bin/switch-to-configuration test"),
                ]
                beta.succeed(f"tr '\\0' ' ' < /proc/$(jq -e .content.pid {current})/cmdline | grep -q -- --port-min=35000")
                # A call on the new media ports, which goes on through the change
                # back.
                late = ("sdes-phone", 5559, "sip:1001@srtp.example.test")
                dial_phone(*late)
                # Another instance of the gateway, which learns the phones'
                # registrations.
                alpha.succeed("systemctl start gateway.service")
                alpha.wait_until_succeeds(rpc + "ul.dump | grep -q 'AoR: phone@'", timeout=90)
                # Back to the gateway's media ports, with another setting of Kamailio,
                # whose new generation takes new connections and calls.
                supervisor = beta.succeed("systemctl show gateway --property=MainPID --value").strip()
                beta.succeed(f"jq -e '.content | length == 1' {generations}")
                registered_tcp = int(alpha.succeed("journalctl -u tcp-phone | grep -c '200 OK ()'").strip())
                # An application's call that rings at a provider over UDP while
                # Kamailio is replaced: the answer comes to the new one, which
                # passes it on to the one that holds the call, with the address
                # that it came from for its private Contact.
                gateway = mesh_address(beta, "gateway", "${gatewayId}")
                voice = mesh_address(alpha, "voice", "${voiceId}")
                alpha.succeed("mkfifo /run/slow-provider-answer")
                alpha.succeed(
                    "systemd-run --unit=slow ${sipp} -sf ${slowProvider} -i 192.168.1.1 -p 5070 -mi 192.168.1.1 -rtp_echo -m 1"
                    + " -timeout 120 -timeout_error -trace_err -trace_logs -nostdin -trace_msg -message_file /tmp/slow.log"
                )
                alpha.succeed(
                    f"systemd-run --unit=ringing nsenter --net=/run/idr-mesh-netns/voice/namespace ${sipp} -sf ${appAlaw} [{gateway}]:5060"
                    + f" -s +15550103 -key domain provider.test -i {voice} -p 5091 -m 1 -d 6000 -timeout 120 -timeout_error -trace_err -nostdin"
                    + " -trace_msg -message_file /tmp/ringing.log"
                )
                alpha.wait_until_succeeds("grep -q 'SIP/2.0 180 Ringing' /tmp/slow.log && grep -q 'SIP/2.0 180 Ringing' /tmp/ringing.log", timeout=30)
                steps.append(replace("/run/booted-system/specialisation/dialogs/bin/switch-to-configuration test"))
                beta.wait_until_succeeds(f"jq -e '(.content | length == 2) and any(.content[]; .state == \"draining\")' {generations}", timeout=60)
                assert beta.succeed("systemctl show gateway --property=MainPID --value").strip() == supervisor
                # Still ringing when the new one took over, and answered then.
                alpha.fail("grep -q 'SIP/2.0 200 OK' /tmp/slow.log")
                alpha.succeed("timeout 10 sh -c 'echo replaced > /run/slow-provider-answer'")
                # The new one has the call's dialog, with the address that the
                # answer came from for its private Contact, where pings go.
                beta.wait_until_succeeds(rpc + "dlg.list | grep -q 'alias=192.168.1.1~5070~1'", timeout=45)
                beta.succeed(rpc + "dlg.list | grep -qw 'lifetime: 86400'")
                for unit in ["ringing", "slow"]:
                    alpha.wait_until_fails(f"systemctl is-active {unit}", timeout=60)
                    result = alpha.succeed(f"systemctl show {unit} --property=Result --value").strip()
                    if result != "success":
                        print(alpha.succeed("tr -d '\\r' < /tmp/slow.log; echo ====; tr -d '\\r' < /tmp/ringing.log"))
                    assert result == "success", (unit, result)
                # The provider challenged the INVITE, so the new Kamailio sent the
                # ACK and BYE one higher in CSeq, and the BYE's answer back.
                alpha.succeed("tr -d '\\r' < /tmp/slow.log | grep -q '^CSeq: 2 ACK'")
                alpha.succeed("tr -d '\\r' < /tmp/slow.log | grep -q '^CSeq: 3 BYE'")
                alpha.succeed("tr -d '\\r' < /tmp/ringing.log | awk -v status='SIP/2.0 200 OK' -v cseq='CSeq: 2 BYE' -f ${receivedReply}")
                alpha.sleep(3)
                # The phones' BYEs reach LiveKit through the new Kamailio.
                before = byes()
                ended = now()
                for service, control, uri in calls + [late]:
                    command(alpha, control, "/hangup")
                alpha.wait_until_succeeds(f"test $(journalctl -u voice | grep -c 'BYE from remote') -ge {before + 3}", timeout=30)
                wait_left("sip_")
                stop_capture(beta, "long-public")
                stop_capture(beta, "long-mesh")
                # The restart brought rtpengine back at the first try, which the
                # length of the pause does not tell.
                assert beta.succeed("systemctl show gateway-rtpengine --property=NRestarts --value").strip() == "0"

                # A capture's audio packets: when each passed, the port that it came
                # from, and its SSRC and sequence number, which the gateway keeps.
                # Through a file: the driver loses parts of large outputs when the
                # host is busy.
                def audio(name, expression):
                    beta.succeed(f"tcpdump -tt -vv -T rtp -r /tmp/{name}.pcap -n '{expression}' 2>/dev/null > /tmp/shared/{name}.txt")
                    lines = (beta.shared_dir / f"{name}.txt").read_text().splitlines()
                    packets = [re.search(r"^(\S+) .*\.(\d+) > \S+: udp/rtp \d+ c[08] [* ]*(\d+) \d+ (\d+)$", line) for line in lines]
                    return [(float(packet[1]), packet[2], (packet[4], packet[3])) for packet in packets if packet]

                # A stream from the gateway goes on, on its port, until the hangups.
                # What comes to the gateway for it goes on at once while rtpengine
                # is replaced. A restart silences it for a second, or for some on a
                # busy host; an rtpengine has ten to become ready.
                def check(direction, came, went, changes):
                    assert went[0][0] < changes[0][1] and went[-1][0] > ended - 1.0, (direction, went[0], went[-1], changes, ended)
                    left = {packet: time for time, _, packet in reversed(went)}
                    sources = {source for source, _ in left}
                    # A hole in the sequence numbers is audio that was sent, but never
                    # came to the gateway.
                    for source in sources:
                        numbers = [int(number) for time, _, (origin, number) in came if origin == source and time < ended]
                        offsets = {(number - numbers[0] + 32768) % 65536 for number in numbers}
                        holes = max(offsets) - min(offsets) + 1 - len(offsets)
                        assert holes <= 4, (direction, source, holes)
                    for (change, began), until in zip(changes, [began for _, began in changes[1:]] + [ended]):
                        passed = {packet: time for time, _, packet in came if packet[0] in sources and began <= time < until}
                        lost = sum(packet not in left for packet in passed)
                        late = max((left[packet] - time for packet, time in passed.items() if packet in left), default=0.0)
                        print(f"{direction}, {change}: lost {lost} of {len(passed)} packets, {lost * 0.02:.2f} s, the others at most {late:.2f} s late")
                        if change == "systemctl restart gateway-rtpengine":
                            assert lost * 0.02 < 10, (direction, change, lost)
                        else:
                            assert lost <= 4 and late < 1.0, (direction, change, lost, late)

                for direction, came, name, expression in [
                    ("to the phones", audio("long-mesh", "udp src portrange 10000-10100"), "long-public", "ip6 src ${hosts.beta.address} and udp dst portrange 40000-40999"),
                    ("to LiveKit", audio("long-public", "ip6 dst ${hosts.beta.address} and udp src portrange 40000-40999"), "long-mesh", "udp dst portrange 10000-10100"),
                ]:
                    # The two calls from the start, on the gateway's ports, and the
                    # call on the other ports.
                    for ports, calls_there, changes in [("20000-29999", 2, steps), ("35000-35999", 1, steps[-1:])]:
                        found = {}
                        for packet in audio(name, f"udp src portrange {ports} and {expression}"):
                            found.setdefault(packet[1], []).append(packet)
                        assert len(found) == calls_there, (direction, ports, list(found))
                        for went in found.values():
                            check(direction, came, went, changes)
                for service in ["dtls-phone", "sdes-phone"]:
                    alpha.fail(f"journalctl -u {service} | grep -q 'failed to decrypt'")

            with subtest("LiveKit calls the phone over TCP through the connection that the replaced Kamailio holds"):
                beta.succeed(rpc + "ul.dump | grep -q 'AoR: tcpphone@'")
                before = established("tcp-phone")
                dial("phones", "tcpphone", "to-tcpphone")
                alpha.wait_until_succeeds(f"test $(journalctl -u tcp-phone | grep -c 'Call established') -gt {before}", timeout=30)
                # While the replaced one still drains, and the phone has not
                # registered again.
                beta.succeed(f"jq -e '(.content | length == 2) and any(.content[]; .state == \"draining\")' {generations}")
                assert int(alpha.succeed("journalctl -u tcp-phone | grep -c '200 OK ()'").strip()) == registered_tcp
                leave("to-tcpphone")
                # The replaced one stops after the drain limit.
                beta.wait_until_succeeds(f"jq -e '.content | length == 1' {generations}", timeout=90)

            with subtest("the new Kamailio gives a fresh call the configured dialog timeout"):
                # The TCP call starts on the generation holding the connection.
                # A fresh UDP INVITE goes straight to the new one.
                dial_phone(*calls[0])
                beta.succeed(rpc + "dlg.list | grep -qw 'lifetime: 86400'")
                command(alpha, calls[0][1], "/hangup")
          ''
          + lib.optionalString main ''
            with subtest("requests for no party get no answer"):
                alpha.fail(
                    "${sipp} -sn uac [${hosts.beta.address}]:5060 -s 9999 -i ${hosts.alpha.address} -p 5071"
                    + " -m 1 -timeout 5 -timeout_error -nostdin -trace_msg -message_file /tmp/silence.log"
                )
                alpha.succeed("grep -q 'message sent' /tmp/silence.log")
                alpha.fail("grep -q 'message received' /tmp/silence.log")

            with subtest("another instance of the gateway sends a call to the one that the phone registered with"):
                # An application's call, to alpha's instance, reaches the phone
                # through beta's, which records the route, and so do its ACK and
                # BYE.
                alpha.succeed("systemctl start gateway.service")
                alpha.wait_until_succeeds(rpc + "ul.dump | grep -q 'AoR: phone@'", timeout=90)
                gateway = mesh_address(alpha, "gateway", "${gatewayId}")
                holder = mesh_address(beta, "gateway", "${gatewayId}")
                voice = mesh_address(alpha, "voice", "${voiceId}")
                # UDP can deliver the phone's 180 Ringing after the 200 OK.
                alpha.succeed(
                    f"nsenter --net=/run/idr-mesh-netns/voice/namespace ${sipp} -sf ${appUac} [{gateway}]:5060 -s phone -key domain sip.example.test"
                    + f" -i {voice} -p 5090 -m 1 -d 2000 -pause_msg_ign -timeout 30 -timeout_error -trace_err -nostdin -trace_msg -message_file /tmp/replica.log"
                )
                alpha.succeed(f"grep -q 'Record-Route: <sip:\\[{holder}\\]' /tmp/replica.log")
                alpha.succeed("systemctl stop gateway.service")

            with subtest("a stopping gateway ends its registration"):
                alpha.fail("grep -q 'Expires: 0' /tmp/registrar.log")
                beta.succeed("systemctl stop gateway.service")
                # The REGISTER with Expires 0, and again with credentials.
                alpha.succeed("test \"$(grep -c 'Expires: 0' /tmp/registrar.log)\" -ge 2")
                alpha.succeed("systemctl is-active registrar")

            with subtest("a gateway that lost its state directory reaches the phone by the registration in its data directory"):
                # The stopped gateway left nothing outside the data directory.
                beta.succeed("systemctl stop /var/lib/private/idr-sip-gateway")
                beta.succeed("rmdir /var/lib/private/idr-sip-gateway")
                accepted = "journalctl -u phone | grep -c '200 OK ()'"
                before = int(alpha.succeed(accepted).strip())
                beta.succeed("systemctl start gateway.service")
                # alpha's instance, which could share the registration, is stopped.
                beta.wait_until_succeeds(rpc + "ul.dump | grep -q 'AoR: phone@'", timeout=120)
                alpha.wait_until_succeeds(
                    f"nsenter --net=/run/idr-mesh-netns/voice/namespace ${sipp} -sf ${appUac} [{holder}]:5060 -s phone -key domain sip.example.test"
                    + f" -i {voice} -p 5090 -m 1 -d 2000 -pause_msg_ign -timeout 30 -timeout_error -nostdin",
                    timeout=90,
                )
                # The phone has not registered again.
                assert int(alpha.succeed(accepted).strip()) == before
          '';
      });
  in {
    # The second half apart, so that each takes less than five minutes.
    checks.sip-gateway = gatewayCheck "sip-gateway" true;
    checks.sip-gateway-replacement = gatewayCheck "sip-gateway-replacement" false;
  };
}
