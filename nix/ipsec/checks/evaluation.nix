# Check the public interface from both sides of a generated attachment. The
# credential references here point to fixture paths on the gateway only.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    gatewayId = "111111111111";
    secondId = "333333333333";
    workloadId = "222222222222";
    key = {
      path = "/run/keys/customer";
      group = "root";
      reloadTarget = "customer-reload.target";
      restartTarget = "customer-restart.target";
    };
    base = {
      remoteAddresses = ["192.0.2.1"];
      localId = "@our-site";
      remoteId = "@customer";
      localSubnets = ["10.20.30.0/24"];
      remoteSubnets = ["10.40.50.0/24"];
      authentication.psk = key;
      attachments.${workloadId} = {
        addresses = ["10.20.30.1"];
        inbound = [
          {
            proto = "tcp";
            port = 5060;
          }
        ];
        outboundLocal = [
          {
            proto = "udp";
            port = {
              from = 20000;
              to = 29999;
            };
          }
        ];
      };
    };
    evaluate = extra:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
        specialArgs = {inherit (top) inputs;};
        modules = let
          gateway = id: settings: {
            imports = [top.self.modules.service.ipsec];
            idr.mesh = {
              inherit id;
              peers.${workloadId}.psk = {
                sopsFile = ../../mesh/checks/fixtures/rbac-project/nix/machine/mesh-host/mesh-etcd.enc.json;
                key = "password";
              };
            };
            idr.ipsec = lib.recursiveUpdate base settings;
          };
        in [
          ({config, ...}: {
            imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh ipsec sops secrets systemd;};
            idr.mesh.etcd.main = {
              ipv6Prefix = "fd5a:1c3e:9b27";
              endpoint = "http://localhost:2379";
            };
            system.services = {
              gateway = gateway gatewayId extra;
              second = gateway secondId {
                remoteId = "@second";
                localSubnets = ["10.20.30.0/24" "fd42::/64"];
                remoteSubnets = ["10.40.51.0/24" "2001:db8:7::/64"];
                attachments.${workloadId}.addresses = ["10.20.30.1" "fd42::2"];
              };
              client = {
                imports = map (name: config.system.services.${name}.idr.ipsec.attachments.${workloadId}.module) ["gateway" "second"];
                process.argv = ["/bin/true"];
              };
            };
          })
        ];
      }).config.system.services;
    good = evaluate {};
    client = good.client;
    dualStack = evaluate {
      localSubnets = base.localSubnets ++ ["fd42::/64"];
      remoteSubnets = base.remoteSubnets ++ ["fd43::/64"];
      attachments.${workloadId}.addresses = ["10.20.30.1" "fd42::1"];
    };
    failures = service: map (x: x.message) (lib.filter (x: !x.assertion) service.assertions);
    refuses = fragment: extra: lib.any (lib.hasInfix fragment) (failures (evaluate extra).gateway);
    invalidAttachment = settings: let
      site = (evaluate {attachments.${workloadId} = settings;}).gateway.idr.ipsec;
      inherit (site.attachments.${workloadId}) addresses inbound;
    in
      !(builtins.tryEval (builtins.deepSeq [addresses inbound] true)).success;
  in {
    checks.ipsec-evaluation = assert lib.assertMsg (failures good.gateway == [] && failures client == []) "Native IPsec gateway and generated attachment should evaluate: ${builtins.toJSON (failures good.gateway ++ failures client)}";
    assert lib.assertMsg (client.idr.mesh.id == workloadId && client.idr.ipsecAttachment.addresses == ["10.20.30.1" "fd42::2"] && lib.attrNames client.idr.ipsecRouting.attachments == [gatewayId secondId] && client.idr.ipsecRouting.attachments.${gatewayId}.remoteCidrs == base.remoteSubnets) "Workload received incorrect IPsec addresses or routes";
    assert lib.assertMsg (good.gateway.idr.ipsec.credentials == {psk = key.path;} && client.idr.secrets == {}) "IKE credentials must resolve on the gateway machine only";
    assert lib.assertMsg (!(good.gateway.idr.telemetry.metrics ? ipsec)) "A gateway without a collector must not request a metrics file";
    assert lib.assertMsg (
      failures dualStack.gateway
      == []
      && dualStack.client.idr.ipsecRouting.attachments.${gatewayId}.remoteCidrs == ["10.40.50.0/24" "fd43::/64"]
    ) "A dual-stack attachment must route native traffic in both families";
    assert lib.assertMsg (lib.any (lib.hasInfix "overlapping destination prefixes") (failures
      (evaluate {
        localSubnets = ["fd42::/64"];
        remoteSubnets = ["2001:db8:0007::/64"];
        attachments.${workloadId}.addresses = ["fd42::3"];
      }).client)) "Equal destinations through different gateways must fail, including alternate IPv6 spellings";
    assert refuses "either a runtime PSK" {authentication.ca = key;};
    assert refuses "with ikeProposals" {swanctl.connection.proposals = ["aes256-sha256-modp2048"];};
    assert refuses "a local traffic selector" {attachments.${workloadId}.addresses = ["10.99.99.99"];};
    assert invalidAttachment {addresses = ["::ffff:10.20.30.1"];};
    assert invalidAttachment {
      inbound = [
        {
          proto = "udp";
          port = {
            from = 20000;
            to = 19999;
          };
        }
      ];
    };
    assert refuses "reachable customer prefixes" {attachments.${workloadId}.remoteSubnets = ["0.0.0.0/0"];};
    assert refuses "all remote endpoints in the same address family" {
      localAddress = "192.0.2.9";
      remoteAddresses = ["192.0.2.1" "2001:db8::1"];
    };
      pkgs.runCommand "ipsec-evaluation" {} "touch $out";
  };
}
