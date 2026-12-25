# The tunnel alone, between namespaces of one machine. The machine is also the
# NAT gateway of two clients that reach a public one without a server.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      checks.connectivity-datagram = let
        haskellPackages = pkgs.callPackage ../../../haskell/package-set.nix {};
        forward =
          pkgs.writers.writeHaskellBin "datagram-forward" {
            inherit (haskellPackages) ghc;
            libraries = [(haskellPackages.callPackage ../. {}) haskellPackages.network];
          }
          (builtins.readFile ./fixtures/Forward.hs);
        traffic = pkgs.writers.writePython3Bin "datagram-traffic" {doCheck = false;} (builtins.readFile ./fixtures/traffic.py);
        address = values: {
          ipv4.addresses = lib.mkForce (map (ip: {
            address = ip;
            prefixLength = 24;
          }) (lib.toList values));
        };
        connected = {
          imports = with top.self.modules.nixos; [connectivity sops];
          boot.kernelModules = ["wireguard"];
          environment.systemPackages = [pkgs.wireguard-tools];
          networking = {
            useDHCP = false;
            nftables.enable = true;
          };
          # A public test fixture.
          idr.secrets.demo-psk.exec = "echo connectivity-datagram-introduction";
          idr.connectivity.enable = true;
          idr.network.wireguardMTU.interfaces.tunnel = {
            interface = "wg0";
            transportNamespace = "root";
          };
          specialisation.moved.configuration.idr.connectivity.ipv4Prefix = "10.249";
        };
        client = value: {config, ...}: {
          imports = [connected];
          virtualisation.vlans = [2];
          networking = {
            interfaces.eth1 = address value;
            defaultGateway = {
              address = "192.168.2.1";
              interface = "eth1";
            };
          };
          idr.connectivity.peers.demo = {
            psk = config.idr.secrets.demo-psk;
            ports = [30001];
            addresses = ["203.0.113.11"];
          };
        };
      in
        pkgs.testers.runNixOSTest {
          imports = with top.self.modules.nixosTest; [base];
          name = "connectivity-datagram";
          globalTimeout = 10 * 60;
          defaults._module.args.inputs = top.inputs;
          nodes = {
            machine = {
              boot.kernelModules = ["tun" "wireguard"];
              networking = {
                firewall.enable = false;
                useDHCP = false;
                interfaces.eth1 = address "203.0.113.2";
                interfaces.eth2 = address "192.168.2.1";
                nat = {
                  enable = true;
                  internalInterfaces = ["eth2"];
                  externalInterface = "eth1";
                };
                nftables = {
                  enable = true;
                  # Shared UDP takes four bytes from the inner MTU.
                  tables.wire = {
                    family = "inet";
                    content = ''
                      counter direct {}
                      counter punched {}
                      chain forward {
                        type filter hook forward priority 0; policy accept;
                        # Only the secondary address accepts and answers checks.
                        ip saddr 203.0.113.1 drop
                        ip daddr 203.0.113.1 drop
                        iifname eth2 ip length 1480 udp dport 30001 counter name direct
                        iifname eth2 ip length 1480 udp dport 61009 counter name punched
                      }
                    '';
                  };
                };
              };
              virtualisation.cores = 4;
              virtualisation.vlans = [1 2];
              environment.systemPackages = [forward traffic pkgs.iperf3 pkgs.wireguard-tools];
            };

            public = {config, ...}: {
              imports = [connected];
              environment.systemPackages = [pkgs.conntrack-tools];
              virtualisation.vlans = [1];
              networking.interfaces.eth1 = address ["203.0.113.1" "203.0.113.11"];
              idr.connectivity.publish.demo = {
                psk = config.idr.secrets.demo-psk;
                ports = [30001];
              };
            };
            first = client "192.168.2.2";
            second = client "192.168.2.3";
          };
          testScript = builtins.readFile ./fixtures/scenario.py;
        };
    };
}
