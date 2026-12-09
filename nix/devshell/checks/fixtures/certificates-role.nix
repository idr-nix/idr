# Copied into the generated role by the test, as the documented example.
top: {lib, ...}: let
  certificate = domain: file: {
    sopsFile = file;
    domains = [domain];
    email = "operator@example.test";
    legoFlags = ["--http" "--http.webroot" "/var/lib/acme-http"];
    envRename.LEGO_CA_CERTIFICATES = "IDR_TEST_ACME_CA";
  };
in {
  flake.modules.nixos.role-tls = lib.modules.importApply ./nixos-module.nix top;
  idr.certs = {
    tls-first = certificate "first.example.test" ./certs.enc.yaml;
    tls-second = certificate "second.example.test" ./certs.enc.yaml;
    tls-third = certificate "third.example.test" ./certs.enc.json;
    # As from a private authority, which the fixture's ACME server stands for.
    tls-fourth = certificate "second.example.test" ./certs.enc.yaml // {acmeServer = "https://acme.test:14000/dir?private";};
    # Made by the updater itself, with no ACME account.
    tls-authority = {
      sopsFile = ./authority.enc.json;
      domains = ["internal.example.test" "192.0.2.1"];
      ca = true;
    };
  };
}
