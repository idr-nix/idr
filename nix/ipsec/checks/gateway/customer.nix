# A customer router uses the stock NixOS strongSwan module and ordinary
# policy-based IPsec. Its loopback addresses stand in for customer hosts.
{sites}: {
  lib,
  pkgs,
  ...
}: let
  ipFamily = address:
    if lib.hasInfix ":" address
    then 6
    else 4;
  addresses = lib.concatMap (site: site.localAddresses) (lib.attrValues sites);
  localAddresses = family:
    map (address: {
      inherit address;
      prefixLength =
        if family == 6
        then 128
        else 32;
    }) (lib.filter (address: ipFamily address == family) addresses);
  certificates = lib.filterAttrs (_: site: site ? credentials) sites;
  psks = lib.filterAttrs (_: site: site ? psk) sites;
  configFor = name: site: {
    version = 2;
    local_addrs = [site.localAddress];
    remote_addrs = site.remoteAddresses or [site.remoteAddress];
    proposals = ["aes256-sha256-prfsha256-ecp384"];
    mobike = false;
    encap = site.forceEncapsulation or false;
    local.main =
      {
        id = site.localId;
        auth =
          if site ? psk
          then "psk"
          else "pubkey";
      }
      // lib.optionalAttrs (site ? credentials) {certs = ["${name}.pem"];};
    remote.main =
      {
        id = site.remoteId;
        auth =
          if site ? psk
          then "psk"
          else "pubkey";
      }
      // lib.optionalAttrs (site ? credentials) {cacerts = ["${name}.pem"];};
    children.${name} = {
      local_ts = site.localSubnets;
      remote_ts = site.remoteSubnets;
      esp_proposals = ["aes256gcm16-ecp384"];
    };
  };
  # The driver rotates these synthetic credentials at runtime.
  secretPath = name: "/run/ipsec-test/${name}.conf";
  secretFile = name: site:
    pkgs.writeText "ipsec-customer-${name}.conf" ''
      secrets {
        ike-${name} {
          id-1 = "${site.localId}"
          id-2 = "${site.remoteId}"
          secret = "${site.psk}"
        }
      }
    '';
in {
  idr.mesh.enable = lib.mkForce false;
  idr.mesh.etcd = lib.mkForce {};
  idr.etcd.proxy = lib.mkForce {};
  networking.firewall.enable = false;
  networking.interfaces.lo = {
    ipv4.addresses = localAddresses 4;
    ipv6.addresses = localAddresses 6;
  };
  # Loopback exists before udev starts. Bring up the protected host
  # addresses before the test's daemons bind their listening sockets.
  systemd.services.network-addresses-lo = lib.mkIf (addresses != []) {
    wantedBy = ["network-online.target"];
    before = ["network-online.target"];
  };
  environment.systemPackages = [pkgs.strongswan];
  environment.etc =
    lib.concatMapAttrs (name: site: {
      "swanctl/x509/${name}.pem".source = site.credentials.certificate;
      "swanctl/x509ca/${name}.pem".source = site.credentials.ca;
      "swanctl/private/${name}.pem".source = site.credentials.privateKey;
    })
    certificates;
  systemd.tmpfiles.rules =
    ["d /run/ipsec-test 0700 root root -"]
    ++ lib.mapAttrsToList (name: site: "C ${secretPath name} 0400 root root - ${secretFile name site}") psks;
  services.strongswan-swanctl = {
    enable = true;
    includes = map secretPath (lib.attrNames psks);
    swanctl.connections = lib.mapAttrs configFor sites;
  };
}
