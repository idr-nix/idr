# Copied into the generated role by the test, as the documented example.
top: {
  lib,
  config,
  ...
}: let
  certificate = domain: file: extra: {
    sopsFile = file;
    generate.acme =
      {
        domains = [domain];
        email = "operator@example.test";
        legoFlags = ["--http" "--http.webroot" "/var/lib/acme-http"];
        envRename.LEGO_CA_CERTIFICATES = "IDR_TEST_ACME_CA";
      }
      // extra;
  };
in {
  idr.meta.roles.tls.id = "7c5a1e9b3d20";
  flake.modules.nixos.role-tls = lib.modules.importApply ./nixos-module.nix top;
  idr.secrets = {
    tls-first = certificate "first.example.test" ./certs.enc.yaml {} // {rotate = null;};
    tls-second = certificate "second.example.test" ./certs.enc.yaml {};
    tls-third = certificate "third.example.test" ./certs.enc.json {};
    # The first domain and the server of tls-second.
    tls-shared = certificate "second.example.test" ./certs.enc.json {domains = ["second.example.test" "fourth.example.test"];};
    # As from a private authority, which the fixture's ACME server stands for.
    tls-fourth = certificate "second.example.test" ./certs.enc.yaml {acmeServer = "https://acme.test:14000/dir?private";};
    # Made by the updater itself, with no ACME account.
    tls-authority = {
      sopsFile = ./authority.enc.json;
      generate.ca.domains = ["internal.example.test" "192.0.2.1"];
    };
    root.certificateOf = config.idr.secrets.tls-authority;
    next-root.nextOf = config.idr.secrets.root;
  };
}
