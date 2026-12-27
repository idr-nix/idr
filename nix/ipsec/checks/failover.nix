# The customer reaches one stable private workload through two gateway
# machines. The two tests model different public networks and failure modes.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guestPkgs = pkgs.pkgsLinux;
    gatewayId = "aaaaaaaaaaaa";
    clientId = "bbbbbbbbbbbb";
    customerOuter = "192.168.1.3";
    floatingOuter = "192.168.1.200";
    candidates = {
      beta = "192.168.1.2";
      west = "192.168.1.4";
    };
    clientIP = "10.40.1.1";
    customerIP = "10.40.2.1";
    clientNet = "10.40.1.0/24";
    customerNet = "10.40.2.0/24";
    tcp = {
      proto = "tcp";
      port = 8080;
    };
    udp = {
      proto = "udp";
      port = {
        from = 8080;
        to = 8081;
      };
    };
    traffic = ["${guestPkgs.python3}/bin/python3" "${./gateway/traffic.py}"];
    psk = "public-test-failover-ike-key";
    hostGate = "idr_singleton_" + builtins.substring 0 16 (builtins.hashString "sha256" "gateway");
    test = floating:
      pkgs.testers.runNixOSTest ({meshFixture, ...}: let
        # On a shared public subnet the provider can transfer the VIP using
        # gratuitous ARP. This fixture attaches it on promotion and withdraws
        # it on clean demotion, as a deployment does for its hosting network.
        virtualAddress = {
          description = "Move the fixture's floating public address onto the active gateway";
          before = ["idr-ipsec-vpn-gateway.service"];
          wants = ["network-online.target"];
          after = ["network-online.target"];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            NetworkNamespacePath = "/run/netns/physical";
            ExecStart = [
              "${guestPkgs.iproute2}/bin/ip address replace ${floatingOuter}/32 dev eth1"
              "${guestPkgs.iputils}/bin/arping -q -U -I eth1 -c 2 ${floatingOuter}"
            ];
            ExecStop = "${guestPkgs.iproute2}/bin/ip address del ${floatingOuter}/32 dev eth1";
          };
        };
        replica = address: {
          idr.network.physical.enable = true;
          system.services.gateway = {
            imports = [top.self.modules.service.ipsec];
            idr.mesh = {
              id = gatewayId;
              peers.${clientId}.psk.exec = "printf '%s' '${meshFixture.psk}'";
              singleton.units = lib.optional floating "test-floating-address";
              singleton.healthTimeoutSeconds = 30;
            };
            idr.ipsec = {
              localAddress =
                if floating
                then floatingOuter
                else address;
              remoteAddresses = [customerOuter];
              localId = "gateway.example.test";
              remoteId = "customer.example.test";
              localSubnets = [clientNet];
              remoteSubnets = [customerNet];
              ikeProposals = ["aes256-sha256-prfsha256-ecp384"];
              espProposals = ["aes256gcm16-ecp384"];
              dpdDelay = "2s";
              authentication.psk.exec = "printf '%s' '${psk}'";
              ha.enable = true;
              attachments.${clientId} = {
                addresses = [clientIP];
                inbound = [tcp];
                outbound = [udp];
              };
            };
          };
          systemd.services.test-floating-address = lib.mkIf floating virtualAddress;
        };
      in {
        name =
          if floating
          then "ipsec-floating-failover"
          else "ipsec-gateway-failover";
        imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
        defaults = {imports = [top.self.modules.nixos.ipsec];};
        nodes = {
          # Keep the workload and the lease authority running through loss of
          # either gateway. The original fixture provides mesh auth on beta.
          alpha = {nodes, ...}: {
            system.services.client = {
              imports = [nodes.beta.system.services.gateway.idr.ipsec.attachments.${clientId}.module];
              process.argv = traffic ++ ["listen" "--addresses" "0.0.0.0" "--ports" "8080"];
            };
          };
          beta = replica candidates.beta;
          west = {
            imports = [(replica candidates.west)];
            idr.mesh = {
              publicAddresses = [candidates.west];
              etcd.main = {
                username = "mesh-west";
                password.exec = "printf '%s' 'public-test-mesh-west'";
              };
            };
          };
          customer = {
            imports = [
              (import ./gateway/customer.nix {
                sites.site = {
                  localAddress = customerOuter;
                  remoteAddresses =
                    if floating
                    then [floatingOuter]
                    else lib.attrValues candidates;
                  localId = "customer.example.test";
                  remoteId = "gateway.example.test";
                  localSubnets = [customerNet];
                  remoteSubnets = [clientNet];
                  localAddresses = [customerIP];
                  inherit psk;
                };
              })
            ];
            systemd.services.customer-echo = {
              wantedBy = ["multi-user.target"];
              wants = ["network-online.target"];
              after = ["network-online.target"];
              serviceConfig.ExecStart = lib.escapeShellArgs (traffic ++ ["listen" "--addresses" customerIP "--ports" "8080"]);
            };
            systemd.services.delayed-reply = {
              wants = ["network-online.target"];
              after = ["network-online.target"];
              serviceConfig.ExecStart = "${guestPkgs.python3}/bin/python3 ${./failover/flow.py} server ${customerIP} ${clientIP}";
            };
          };
        };
        testScript =
          meshFixture.script
          + ''
            floating = ${
              if floating
              then "True"
              else "False"
            }
            vip = "${floatingOuter}"
            customer_ip = "${customerIP}"
            customer_outer = "${customerOuter}"
            workload_ip = "${clientIP}"
            host_gate = "${hostGate}"
            socat = "${lib.getExe guestPkgs.socat}"
            candidates = {"beta": "${candidates.beta}", "west": "${candidates.west}"}
            echo_client = "${lib.concatStringsSep " " traffic} exchange"
            held_flow = "${guestPkgs.python3}/bin/python3 ${./failover/flow.py} workload ${customerIP} ${clientIP}"
          ''
          + builtins.readFile ./failover/test.py;
      });
  in {
    checks.ipsec-gateway-failover = test false;
    checks.ipsec-floating-failover = test true;
  };
}
