# Check the public interface from both sides of a generated attachment. The
# credential references here point to fixture paths on the gateway only.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    gatewayId = "111111111111";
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
        modules = [
          ({config, ...}: {
            imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh ipsec sops secrets systemd;};
            idr.mesh.etcd.main = {
              ipv6Prefix = "fd5a:1c3e:9b27";
              endpoint = "http://localhost:2379";
            };
            system.services = {
              gateway = {
                imports = [top.self.modules.service.ipsec];
                idr.mesh = {
                  id = gatewayId;
                  peers.${workloadId}.psk = {
                    sopsFile = ../../mesh/checks/fixtures/rbac-project/nix/machine/mesh-host/mesh-etcd.enc.json;
                    key = "password";
                  };
                };
                idr.ipsec = lib.recursiveUpdate base extra;
              };
              client = {
                imports = [config.system.services.gateway.idr.ipsec.attachments.${workloadId}.module];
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
  in {
    checks.ipsec-evaluation = assert lib.assertMsg (failures good.gateway == [] && failures client == []) "Native IPsec gateway and generated attachment should evaluate: ${builtins.toJSON (failures good.gateway ++ failures client)}";
    assert lib.assertMsg (client.idr.mesh.id == workloadId && client.idr.ipsecAttachment.addresses == ["10.20.30.1"] && client.idr.ipsecRouting.attachment.remoteCidrs == base.remoteSubnets) "Workload received incorrect IPsec addresses or routes";
    assert lib.assertMsg (good.gateway.idr.ipsec.credentials == {psk = key.path;} && client.idr.secrets == {}) "IKE credentials must resolve on the gateway machine only";
    assert lib.assertMsg (
      failures dualStack.gateway
      == []
      && dualStack.client.idr.ipsecRouting.attachment.remoteCidrs == ["10.40.50.0/24" "fd43::/64"]
    ) "A dual-stack attachment must route native traffic in both families";
    assert refuses "either a runtime PSK" {authentication.ca = key;};
    assert refuses "a local traffic selector" {attachments.${workloadId}.addresses = ["10.99.99.99"];};
    assert refuses "reachable customer prefixes" {attachments.${workloadId}.remoteSubnets = ["0.0.0.0/0"];};
    assert refuses "all remote endpoints in the same address family" {
      localAddress = "192.0.2.9";
      remoteAddresses = ["192.0.2.1" "2001:db8::1"];
    };
      pkgs.runCommand "ipsec-evaluation" {} "touch $out";
  };
}
