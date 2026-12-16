{
  top,
  lib,
  pkgs,
}: let
  inherit (lib) types mkOption;
  secret = top.idr-lib.types.secret;
in {
  # Only privileged processes may bind it, so no local process can take over a
  # member's peer traffic while the member is down.
  peerPort = 1023;
  membershipPort = 1022;
  # A group of its own for each member: others on the machine read no key of it.
  tlsGroup = name: "idr-etcd-tls-${top.idr-lib.shortHash 12 name}";
  tlsUnit = name: "idr-etcd-tls-issue-${name}";
  tlsState = name: "/var/lib/idr-etcd-tls/${name}";

  options = prefix: clusterName: name: let
    memberAddress = cluster: label: top.idr-lib.mkIPv6 prefix (builtins.toJSON [cluster label]);
  in {
    dataDir = mkOption {
      type = types.path;
      description = "Existing persistent directory or mounted dataset for member data.";
    };
    ca = mkOption {
      type = types.nullOr types.raw;
      default = null;
      example = lib.literalExpression ''top.config.idr.certs."etcd-<id>"'';
      description = ''
        The cluster's certificate authority from `idr.certs`,
        declared with `ca = true`. The member issues its own
        certificate with it, for `publicHostname`, and issues it
        again each day. Set this or `cert` and `certKey`.
      '';
    };
    certDays = mkOption {
      type = top.idr-lib.types.atLeast 3;
      default = 7;
      description = "Days for which a certificate that the member issues with `ca` is valid.";
    };
    crossCertificates = mkOption {
      type = types.ints.positive;
      default = 4;
      description = ''
        How many replacements of `ca` back the member still serves
        clients that trust only an earlier authority.
      '';
    };
    cert = mkOption {
      type = types.nullOr secret;
      default = null;
      description = "Client endpoint TLS certificate chain in PEM format, without `ca`.";
    };
    certKey = mkOption {
      type = types.nullOr secret;
      default = null;
      description = "Client endpoint TLS private key in PEM format, without `ca`.";
    };
    publicHostname = mkOption {
      type = types.str;
      description = "Advertised client hostname, matching the TLS certificate.";
    };
    publicPort = mkOption {
      type = types.port;
      default = 2379;
      description = "HTTPS client listening port; local instances need distinct ports.";
    };
    allowedIPs = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "IPv4 or IPv6 client addresses or CIDR ranges allowed through the firewall.";
    };
    address = mkOption {
      internal = true;
      readOnly = true;
      type = types.str;
      default = memberAddress clusterName name;
      defaultText = "IPv6 address derived from the cluster and member names.";
    };
    membershipCoordinator = mkOption {
      type = types.nullOr (types.strMatching "[A-Za-z0-9_.-]+") // {emptyValue = {};};
      description = "For an existing cluster, the name of the voter running the RBAC controller for automatic expansion, or null for manual membership. Required but unused during bootstrap.";
    };
    peers = mkOption {
      default = {};
      type = types.attrsOf (types.submodule ({name, ...}: {
        options.address = mkOption {
          internal = true;
          readOnly = true;
          type = types.str;
          default = memberAddress clusterName name;
          defaultText = "IPv6 address derived from the cluster and peer names.";
        };
      }));
      description = "Other members in the initial cluster, keyed by member name.";
    };
  };
}
