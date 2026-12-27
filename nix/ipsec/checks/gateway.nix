top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guestPkgs = pkgs.pkgsLinux;
    traffic = "${lib.getExe guestPkgs.python3} ${./gateway/traffic.py}";
    permitted = 11771;
    restricted = 11772;
    mediaPort = 16041;
    testPorts = map toString [permitted restricted];
    rule = port: map (proto: {inherit proto port;}) ["tcp" "udp"];
    psk = "public-ipsec-test-key-one";
    # These ephemeral test keys sign only the public VM fixtures.
    issue = authority:
      guestPkgs.runCommand "ipsec-test-credentials-${authority}" {nativeBuildInputs = [guestPkgs.openssl];} ''
        mkdir "$out"
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
          -subj '/CN=IPsec test authority ${authority}' -days 36500 \
          -addext basicConstraints=critical,CA:true -addext keyUsage=critical,keyCertSign,cRLSign \
          -keyout ca.key -out "$out/ca.pem"
        for name in gateway customer; do
          openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
            -subj "/CN=$name.ipsec.test/serialNumber=FGT60F0000000001/emailAddress=$name@ipsec.test" -keyout "$out/$name.key" -out "$name.csr"
          cat > extensions <<EOF
        basicConstraints=critical,CA:false
        keyUsage=critical,digitalSignature
        subjectAltName=DNS:$name.ipsec.test
        EOF
          openssl x509 -req -in "$name.csr" -extfile extensions -CA "$out/ca.pem" \
            -CAkey ca.key -CAcreateserial -days 36500 -out "$out/$name.pem"
        done
        rm "$out"/ca.srl
      '';
    certs = issue "initial";
    credentials = name: {
      ca = "${certs}/ca.pem";
      certificate = "${certs}/${name}.pem";
      privateKey = "${certs}/${name}.key";
    };
    sites = {
      site4 = {
        gatewayId = "300000000004";
        workId = "a00000000004";
        work = "work4";
        gatewayOuter = "192.168.1.2";
        customerOuter = "192.168.1.3";
        gatewayIdIke = "@gateway4.ipsec.test";
        customerIdIke = "@customer4.ipsec.test";
        workload = ["10.44.0.4" "fd42:44::4"];
        customer = ["10.45.0.5" "fd42:45::5"];
        localSubnets = ["10.44.0.0/24" "fd42:44::/64"];
        remoteSubnets = ["10.45.0.0/24" "fd42:45::/64"];
        forceEncapsulation = true;
      };
      site6 = {
        gatewayId = "300000000006";
        workId = "a00000000006";
        work = "work6";
        gatewayOuter = "2001:db8:1::2";
        customerOuter = "2001:db8:1::3";
        gatewayIdIke = "@gateway.ipsec.test";
        customerIdIke = "CN=customer.ipsec.test, serialNumber=FGT60F0000000001, emailAddress=customer@ipsec.test";
        workload = ["10.66.0.6" "fd42:66::6"];
        customer = ["10.67.0.7" "fd42:67::7"];
        localSubnets = ["10.66.0.0/24" "fd42:66::/64"];
        remoteSubnets = ["10.67.0.0/24" "fd42:67::/64"];
        forceEncapsulation = false;
      };
    };
    secondSiteAddresses = ["10.44.0.6" "fd42:44::6"];
    peerSource = {
      sopsFile = ../../etcd/checks/fixtures/initial.enc.json;
      format = "json";
      key = "alpha-beta-psk";
    };
    customerSite = name: site:
      {
        localAddress = site.customerOuter;
        remoteAddress = site.gatewayOuter;
        localId = site.customerIdIke;
        remoteId = site.gatewayIdIke;
        localAddresses = site.customer;
        localSubnets = site.remoteSubnets;
        remoteSubnets = site.localSubnets;
        inherit (site) forceEncapsulation;
      }
      // (
        if name == "site4"
        then {inherit psk;}
        else {credentials = credentials "customer";}
      );
    serve = addresses: "${traffic} listen --addresses ${lib.concatStringsSep " " addresses} --ports ${lib.concatStringsSep " " testPorts}";
  in {
    checks.ipsec-gateway = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ipsec-gateway";
      defaults.environment.systemPackages = [guestPkgs.tcpdump];

      nodes = {
        alpha = {
          networking.firewall.filterForward = true;
          networking.interfaces.eth1.ipv6.addresses = [
            {
              address = "2001:db8:1::1";
              prefixLength = 64;
            }
          ];
          idr.mesh.publicAddresses = lib.mkForce ["192.168.1.1" "2001:db8:1::1"];
          idr.network.dns.nameservers = ["192.168.1.3"];
          system.services = lib.mapAttrs' (name: site:
            lib.nameValuePair site.work {
              imports =
                [nodes.beta.system.services.${name}.idr.ipsec.attachments.${site.workId}.module]
                ++ lib.optional (name == "site6") nodes.beta.system.services.site4.idr.ipsec.attachments.${site.workId}.module;
              process.argv =
                [(lib.getExe guestPkgs.python3) "${./gateway/traffic.py}" "listen" "--addresses"]
                ++ site.workload ++ lib.optionals (name == "site6") secondSiteAddresses ++ ["--ports"] ++ testPorts;
              systemd.service = {
                wantedBy = lib.mkOverride 900 [];
                serviceConfig.DynamicUser = true;
              };
              # Give the application a working default route and an allowed
              # public port so tunnel-down checks exercise a real fallback.
              idr.network.links.physical.routes = top.idr-lib.uplinkRoutes (top.idr-lib.portRules (rule permitted));
            })
          sites;
        };
        beta = {
          idr.network.physical.enable = true;
          imports = [top.self.modules.nixos.ipsec top.self.modules.nixos.telemetry];
          idr.ipsec.daemon.settings.charon-systemd.journal.ike = 2;
          networking.interfaces.eth1.ipv6.addresses = [
            {
              address = "2001:db8:1::2";
              prefixLength = 64;
            }
          ];
          systemd.tmpfiles.rules =
            ["C /run/mesh-test-secrets/key4 0400 root root - ${guestPkgs.writeText "ipsec-test-psk" psk}"]
            ++ lib.mapAttrsToList (key: path: "C /run/mesh-test-secrets/${key} 0400 root root - ${path}") (credentials "gateway");
          system.services =
            lib.mapAttrs (name: site: {
              imports = [top.self.modules.service.ipsec];
              idr.mesh = {
                id = site.gatewayId;
                peers = lib.genAttrs ([site.workId] ++ lib.optional (name == "site4") sites.site6.workId) (_: {psk = peerSource;});
              };
              idr.ipsec = {
                localAddress = site.gatewayOuter;
                remoteAddresses = [site.customerOuter];
                localId = site.gatewayIdIke;
                remoteId = site.customerIdIke;
                inherit (site) localSubnets remoteSubnets forceEncapsulation;
                initiate = lib.mkIf (name == "site4") false;
                ikeProposals = ["aes256-sha256-prfsha256-ecp384"];
                espProposals = ["aes256gcm16-ecp384"];
                swanctl = {
                  connection.fragmentation = true;
                  child.life_time = "90m";
                };
                authentication =
                  if name == "site4"
                  then {psk = meshFixture.secret "key4";}
                  else lib.genAttrs ["certificate" "privateKey" "ca"] meshFixture.secret;
                attachments =
                  {
                    ${site.workId} = {
                      filterPorts = name == "site4";
                      remoteSubnets = lib.mkIf (name == "site4") ["10.45.0.5/32" "fd42:45::5/128"];
                      addresses = site.workload;
                      inbound = rule permitted;
                      outbound = rule permitted;
                      outboundLocal = [
                        {
                          proto = "udp";
                          port = mediaPort;
                        }
                      ];
                    };
                  }
                  // lib.optionalAttrs (name == "site4") {
                    ${sites.site6.workId} = {
                      addresses = secondSiteAddresses;
                      inbound = rule permitted;
                      outbound = rule permitted;
                    };
                  };
              };
              systemd.service.wantedBy = lib.mkOverride 900 [];
            })
            sites;
        };
        customer = {
          imports = [(import ./gateway/customer.nix {sites = lib.mapAttrs customerSite sites;})];
          networking.interfaces.eth1.ipv6.addresses = [
            {
              address = "2001:db8:1::3";
              prefixLength = 64;
            }
          ];
          systemd.services.ipsec-test-traffic = {
            wantedBy = ["multi-user.target"];
            wants = ["network-online.target"];
            after = ["network-online.target"];
            serviceConfig = {
              ExecStart = serve (["192.168.1.3"] ++ lib.concatMap (s: s.customer) (lib.attrValues sites));
              Restart = "on-failure";
            };
          };
        };
      };

      testScript = assert nodes.beta.idr.telemetry.sources.idr-ipsec.units == ["idr-ipsec-charon.service"];
      assert lib.all (name: lib.elem "idr-ipsec-vpn-${name}.service" nodes.beta.idr.telemetry.helperUnits.${name}) (lib.attrNames sites);
        meshFixture.script
        + ''
          sites = json.loads('${builtins.toJSON sites}')
          traffic = "${traffic}"
          second_site_addresses = json.loads('${builtins.toJSON secondSiteAddresses}')
          tcpdump = "${lib.getExe guestPkgs.tcpdump}"
          permitted, restricted, media_port = ${toString permitted}, ${toString restricted}, ${toString mediaPort}
          old_psk = "${psk}"
          new_certs = "${issue "replacement"}"
        ''
        + builtins.readFile ./gateway/test.py;
    });
  };
}
