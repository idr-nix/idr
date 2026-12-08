# Two customers' IPv4 SIP trunks and a TURN client reach IPv6 mesh workloads
# through two gateway machines. The gateways negotiate IKE with the stock
# NixOS strongSwan service.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guestPkgs = pkgs.pkgsLinux;
    gatewayId = "aaaaaaaaaaaa";
    secondGatewayId = "777777777777";
    sipId = "bbbbbbbbbbbb";
    turnInId = "cccccccccccc";
    turnOutId = "dddddddddddd";
    voiceId = "eeeeeeeeeeee";
    mediaId = "ffffffffffff";
    storeId = "999999999999";
    sipIP = "10.64.10.1";
    turnInIP = "10.64.10.2";
    turnOutIP = "10.64.10.3";
    phoneIP = "10.64.20.1";
    secondPhoneIP = "10.64.30.1";
    serviceSubnet = "10.64.10.0/24";
    customerSubnet = "10.64.20.0/24";
    secondCustomerSubnet = "10.64.30.0/24";
    customerAddress = "192.168.1.3";
    secondCustomerAddress = "192.168.1.7";
    candidates = {
      east = "192.168.1.4";
      west = "192.168.1.5";
    };
    # Only this synthetic external site uses this IKE credential.
    siteKey = "public-test-ipsec-services";
    secondSiteKey = "public-test-ipsec-second-site";
    coturn = top.self.packages.${guestPkgs.stdenv.hostPlatform.system}.coturn;
    udp = port: {
      inherit port;
      proto = "udp";
    };
    mediaPorts = {
      from = 21000;
      to = 21199;
    };
    relayPorts = {
      from = 22000;
      to = 22199;
    };
    baresipDir = import ../../sip/checks/baresip.nix {pkgs = guestPkgs;};
    voice = baresipDir {
      listen = "[::]:5060";
      account = "<sip:app@voice.test>;regint=0;answermode=auto;catchall=yes";
      control = 5600;
      extra = "net_interface idr-mesh";
    };
    handset = address:
      baresipDir {
        listen = "${address}:5080";
        account = "<sip:phone@${address}>;regint=0;answermode=auto;catchall=yes";
        control = 5600;
        tone = 700;
      };
    handsetUnit = unit: phone: {
      requires = ["handset-network.service"];
      after = ["handset-network.service"];
      serviceConfig = {
        ExecStart = "${guestPkgs.iproute2}/bin/ip netns exec ${unit} ${lib.getExe guestPkgs.baresip} -f ${handset phone}";
        WorkingDirectory = "/tmp";
      };
    };
  in {
    checks.ipsec-services = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      meshKey = {exec = "printf %s ${meshFixture.psk}";};
      serviceMachine = {nodes, ...}: let
        attach = gatewayUnit: id: nodes.east.system.services.${gatewayUnit}.idr.ipsec.attachments.${id}.module;
      in {
        virtualisation.memorySize = lib.mkForce 2048;
        systemd.tmpfiles.rules = ["C /run/mesh-test-secrets/turn-rest 0400 root root - ${guestPkgs.writeText "ipsec-turn-rest" "public-test-turn"}"];
        system.services = {
          sip = {config, ...}: {
            imports = [nodes.alpha.system.services.voice.idr.sip.gateways.main.module (attach "gateway" sipId) (attach "gateway2" sipId)];
            idr.sip.gateway = {
              privateAddresses = config.idr.ipsecAttachment.addresses;
              inherit mediaPorts;
              recovery = {
                key = meshKey;
                store = {
                  id = storeId;
                  psk = meshKey;
                };
              };
            };
          };
          turnin = {
            imports = [turn (attach "gateway" turnInId)];
            idr.coturn = {
              relay = "mesh";
              relayTo = [mediaId];
            };
          };
          turnout = {
            imports = [turn (attach "gateway" turnOutId)];
            idr.coturn = {
              relay = "private";
              privateListeners = false;
              privatePeers = [phoneIP];
            };
          };
        };
      };
      gateway = name: address: {
        idr.mesh = {
          publicAddresses = [address];
          etcd.main = {
            username = "mesh-${name}";
            password.exec = "printf %s public-test-${name}";
          };
        };
        system.services.gateway = {
          imports = [top.self.modules.service.ipsec];
          idr.mesh = {
            id = gatewayId;
            peers = lib.genAttrs [sipId turnInId turnOutId] (_: {psk = meshKey;});
          };
          idr.ipsec = {
            localAddress = address;
            remoteAddresses = [customerAddress];
            localId = "gateway.test";
            remoteId = "customer.test";
            localSubnets = [serviceSubnet];
            remoteSubnets = [customerSubnet];
            authentication.psk.exec = "printf %s ${siteKey}";
            ikeProposals = ["aes256-sha256-prfsha256-ecp384"];
            espProposals = ["aes256gcm16-ecp384"];
            ha.enable = true;
            attachments = {
              ${sipId} = {
                addresses = [sipIP];
                failover = true;
                inherit (nodes.beta.system.services.sip.idr.sip.gateway.ipsecRules) inbound outbound outboundLocal;
              };
              ${turnInId} = {
                addresses = [turnInIP];
                failover = true;
                inherit (nodes.beta.system.services.turnin.idr.coturn.ipsecRules) inbound outbound outboundLocal;
              };
              ${turnOutId} = {
                addresses = [turnOutIP];
                failover = true;
                inherit (nodes.beta.system.services.turnout.idr.coturn.ipsecRules) inbound outbound outboundLocal;
              };
            };
          };
        };
        system.services.gateway2 = {
          imports = [top.self.modules.service.ipsec];
          idr.mesh = {
            id = secondGatewayId;
            peers.${sipId}.psk = meshKey;
          };
          idr.ipsec = {
            localAddress = address;
            remoteAddresses = [secondCustomerAddress];
            localId = "gateway2.test";
            remoteId = "customer2.test";
            localSubnets = [serviceSubnet];
            remoteSubnets = [secondCustomerSubnet];
            authentication.psk.exec = "printf %s ${secondSiteKey}";
            ikeProposals = ["aes256-sha256-prfsha256-ecp384"];
            espProposals = ["aes256gcm16-ecp384"];
            ha.enable = true;
            attachments.${sipId} = {
              addresses = [sipIP];
              failover = true;
              inherit (nodes.beta.system.services.sip.idr.sip.gateway.ipsecRules) inbound outbound outboundLocal;
            };
          };
        };
      };
      turn = {config, ...}: {
        imports = [top.self.modules.service.coturn];
        idr.mesh.peers.${mediaId}.psk = meshKey;
        idr.coturn = {
          privateAddresses = config.idr.ipsecAttachment.addresses;
          settings = {
            realm = "turn.test";
            use-auth-secret = true;
            static-auth-secret = meshFixture.secret "turn-rest";
            no-tcp = true;
            no-tcp-relay = true;
            min-port = relayPorts.from;
            max-port = relayPorts.to;
          };
        };
      };
    in {
      name = "ipsec-services";
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      defaults = {
        imports = [top.self.modules.nixos.ipsec];
        networking.firewall.filterForward = true;
        environment.systemPackages = [coturn guestPkgs.iproute2 guestPkgs.tcpdump guestPkgs.netcat-openbsd];
      };
      nodes =
        lib.mapAttrs gateway candidates
        // {
          alpha = {nodes, ...}: {
            system.services.calls.imports = [nodes.beta.system.services.sip.idr.sip.gateway.recovery.store.module];
            system.services = {
              voice = {
                imports = [top.self.modules.service.sip];
                idr.mesh.id = voiceId;
                idr.sip = {
                  mediaPorts = {
                    from = 40000;
                    to = 40999;
                  };
                  gateways.main = {
                    id = sipId;
                    psk = meshKey;
                    trunks.carrier = {
                      host = phoneIP;
                      port = 5080;
                      domain = "provider.test";
                      sources = [phoneIP];
                      numbers = ["+4930111"];
                    };
                    trunks.carrier2 = {
                      host = secondPhoneIP;
                      port = 5080;
                      domain = "provider2.test";
                      sources = [secondPhoneIP];
                      numbers = ["+4930333"];
                    };
                  };
                };
                process.argv = [(lib.getExe guestPkgs.baresip) "-f" voice];
                systemd.service = {
                  wantedBy = lib.mkOverride 900 [];
                  serviceConfig = {
                    DynamicUser = true;
                    WorkingDirectory = "/tmp";
                    ExecStartPre = guestPkgs.writeShellScript "wait-for-voice-address" ''
                      until ${guestPkgs.iproute2}/bin/ip -6 -o addr show dev idr-mesh scope global | ${guestPkgs.gnugrep}/bin/grep -q ' inet6 '; do
                        ${guestPkgs.coreutils}/bin/sleep 0.25
                      done
                    '';
                  };
                };
              };
              media = {
                imports = [top.self.modules.service.mesh];
                idr.mesh = {
                  id = mediaId;
                  peers.${turnInId} = {
                    psk = meshKey;
                    inbound = [(udp 3480)];
                  };
                  peers.${turnOutId}.psk = meshKey;
                };
                process.argv = [(lib.getExe' coturn "turnutils_peer") "-p" "3480"];
              };
            };
          };
          beta = serviceMachine;
          zulu = {
            imports = [serviceMachine];
            idr.mesh = {
              publicAddresses = ["192.168.1.6"];
              etcd.main = {
                username = "mesh-zulu";
                password.exec = "printf %s public-test-zulu";
              };
            };
          };
          customer = {
            imports = [
              (import ./gateway/customer.nix {
                sites.customer = {
                  localAddress = customerAddress;
                  remoteAddresses = lib.attrValues candidates;
                  localId = "customer.test";
                  remoteId = "gateway.test";
                  localAddresses = [];
                  localSubnets = [customerSubnet];
                  remoteSubnets = [serviceSubnet];
                  psk = siteKey;
                };
                sites.customer2 = {
                  localAddress = secondCustomerAddress;
                  remoteAddresses = lib.attrValues candidates;
                  localId = "customer2.test";
                  remoteId = "gateway2.test";
                  localAddresses = [];
                  localSubnets = [secondCustomerSubnet];
                  remoteSubnets = [serviceSubnet];
                  psk = secondSiteKey;
                };
              })
            ];
            networking.interfaces.eth1.ipv4.addresses = map (address: {
              inherit address;
              prefixLength = 24;
            }) [customerAddress secondCustomerAddress];
            # A veth gives the customer's phone a separate LAN and lets the
            # test observe exactly the signaling and media tuples it receives.
            boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
            systemd.services.strongswan-swanctl = {
              requires = ["handset-network.service"];
              after = ["handset-network.service"];
            };
            systemd.services.handset-network = {
              path = [guestPkgs.iproute2];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              };
              script = ''
                ip netns add handset
                ip link add handset-lan type veth peer name eth0 netns handset
                ip addr add 10.64.20.254/24 dev handset-lan
                ip link set handset-lan up
                ip -n handset link set lo up
                ip -n handset addr add ${phoneIP}/24 dev eth0
                ip -n handset link set eth0 up
                ip -n handset route add default via 10.64.20.254 dev eth0
                ip netns add handset2
                ip link add handset2-lan type veth peer name eth0 netns handset2
                ip addr add 10.64.30.254/24 dev handset2-lan
                ip link set handset2-lan up
                ip -n handset2 link set lo up
                ip -n handset2 addr add ${secondPhoneIP}/24 dev eth0
                ip -n handset2 link set eth0 up
                ip -n handset2 route add default via 10.64.30.254 dev eth0
              '';
              preStop = ''
                ip link del handset-lan
                ip netns del handset
                ip link del handset2-lan
                ip netns del handset2
              '';
            };
            systemd.services.handset = handsetUnit "handset" phoneIP;
            systemd.services.handset2 = handsetUnit "handset2" secondPhoneIP;
          };
        };

      testScript =
        meshFixture.script
        + ''
          phone_ip = "${phoneIP}"
          second_phone_ip = "${secondPhoneIP}"
          sip_ip = "${sipIP}"
          turn_in_ip = "${turnInIP}"
          turn_out_ip = "${turnOutIP}"
          voice_id = "${voiceId}"
        ''
        + builtins.readFile ./services/traffic.py;
    });
  };
}
