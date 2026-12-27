top: {lib, ...}: let
  inherit (top) idr-lib;
  manifest = rootName: aliases: let
    project = "/run/issuer";
    secrets =
      (lib.evalModules {
        modules = [
          {
            options.idr.secrets = lib.mkOption {
              type = lib.types.lazyAttrsOf (idr-lib.types.secretNamed lib.id);
            };
          }
          ({config, ...}: let
            s = config.idr.secrets;
            leaf = name: settings: {
              sopsFile = "${project}/${name}.enc.json";
              generate.certificate =
                {
                  issuer = s.issuing;
                  organizations = ["Example" "Operations"];
                  validDays = 7;
                  renewAfter = 4;
                }
                // settings;
            };
          in {
            idr.secrets = {
              root = {
                sopsFile = "${project}/root.enc.json";
                generate.ca = {
                  commonName = rootName;
                  crossCertificates = null;
                  # Only the lifetime of issued credentials keeps the retired root.
                  retainFor = "0sec";
                };
              };
              rootCert.certificateOf = s.root;
              advance.nextOf = s.rootCert;
              trust.trustBundleOf = s.root;
              issuing = {
                sopsFile = "${project}/issuing.enc.json";
                generate.ca = {
                  issuer = s.root;
                  commonName = "Issuing CA";
                  validDays = 365;
                };
              };
              server = leaf "server" {
                commonName = "Web";
                subjectAltNames = {
                  dns = ["web.example.test"] ++ aliases;
                  ips = ["192.0.2.1"];
                };
              };
              client = leaf "client" {
                commonName = "Reader";
                usages = ["client"];
                subjectAltNames = {
                  uris = ["spiffe://example.test/reader"];
                  emails = ["reader@example.test"];
                };
              };
              current.certificateOf = s.server;
              presentation.chainOf = s.server;
              direct.issuerChainOf = s.server;
            };
          })
        ];
      }).config.idr.secrets;
    plan = import ../plan.nix {
      inherit lib idr-lib secrets;
      self.outPath = project;
    };
  in
    assert secrets.current.source.key == "server_leaf";
    assert secrets.presentation.source.key == "server_cert";
    assert secrets.direct.source.secrets.LEAF.source.key == "server_leaf";
    assert idr-lib.secretSopsFiles [secrets.trust secrets.rootCert secrets.advance] == [];
    assert map (entry: entry.file) (idr-lib.secretSopsFiles [secrets.client]) == ["${project}/client.enc.json"];
      plan.certificates;
in {
  perSystem = {pkgs, ...}: {
    checks.certificates-private = pkgs.testers.runNixOSTest {
      name = "certificates-private";
      defaults = {pkgs, ...}: let
        updater = rootName: aliases:
          import ../package.nix {
            inherit pkgs;
            certs = manifest rootName aliases;
          };
      in {
        environment.systemPackages = [pkgs.age pkgs.gitMinimal pkgs.openssl pkgs.sops pkgs.python3];
        environment.etc = {
          "private-pki.py".source = ./fixtures/private-pki.py;
          "initial-issuer".source = "${updater "Test Root" []}/bin/idr-update-certs";
          "changed-issuer".source = "${updater "Test Root" ["alias.example.test"]}/bin/idr-update-certs";
          "renamed-issuer".source = "${updater "Renamed Root" ["alias.example.test"]}/bin/idr-update-certs";
        };
      };
      containers = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {machine = {};};
      nodes = lib.optionalAttrs (!pkgs.stdenv.hostPlatform.isLinux) {machine.networking.useDHCP = false;};
      testScript = ''
        start_all()
        machine.succeed("python /etc/private-pki.py /etc/initial-issuer /etc/changed-issuer /etc/renamed-issuer")
      '';
    };
  };
}
