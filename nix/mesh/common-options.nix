{
  top,
  lib,
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib.types) portOrRange transportProtocol;
  serviceIdPattern = "[0-9a-f]{12}";
  sharedName = types.strMatching "[a-z0-9][a-z0-9-]{0,62}";
in {
  inherit serviceIdPattern sharedName;
  # Options of a peer, given its configuration.
  peer = peer: {
    psk = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "WireGuard preshared key shared by this pair of services, a secret of `idr.secrets` or one written here as a source. Required for a peer in this service's cluster that is not linked.";
    };
    names = mkOption {
      type = types.listOf (types.strMatching "(\\*\\.)?([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?");
      default = [];
      example = ["vault.example.com" "*.example.com"];
      description = "Domain names that this workload resolves to the peer service's instances. A leading `*.` covers the names below a domain that no other name matches.";
    };
    trust = mkOption {
      type = types.listOf sharedName;
      default = [];
      example = ["ca"];
      description = "For a peer in this service's cluster that is not linked: names from the peer's `idr.mesh.shared`. This workload trusts the PEM certificates in each value's `certificates` list, in addition to the system's. A service finds them in its `/etc/ssl/certs`, without a restart. For a template, the caller that attaches an instance passes them on.";
    };
    maxInstances = mkOption {
      type = types.ints.positive;
      default = 4096;
      description = "Most instances of the peer service that this workload uses; beyond them, it keeps those whose registrations changed least recently.";
    };
    inbound = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Allow connections from this peer on this port or range.";
          };
          proto = mkOption {
            type = transportProtocol;
            description = "Transport protocol of the connections.";
          };
          port = mkOption {
            type = portOrRange;
            example = {
              from = 50000;
              to = 60000;
            };
            description = "Port, or range of ports, of this workload that the peer's instances may connect to.";
          };
        };
      });
      default = {};
      example.postgresql = {
        proto = "tcp";
        port = 5432;
      };
      description = "Ports of this workload that the peer's instances may connect to; none when empty. Connections that this workload opens to the peer need the peer's `inbound` instead.";
    };
    activeInbound = mkOption {
      type = types.raw;
      readOnly = true;
      internal = true;
      default = top.idr-lib.enabledValues peer.inbound;
      description = "Enabled port grants for this peer.";
    };
  };
  service = {
    id = mkOption {
      type = types.strMatching serviceIdPattern;
      example = "222222222222";
      description = "48-bit service ID as twelve lowercase hexadecimal digits. Replicas share this ID.";
    };
    weight = mkOption {
      type = types.ints.between 1 10000;
      default = 1;
      example = 4;
      description = ''
        This instance's capacity relative to the service's other instances,
        for peers that balance load among them. Mesh DNS uses it to choose
        the first address in an answer. Set it per machine.
      '';
    };
    firewall = {
      input = mkOption {
        type = types.lines;
        default = "";
        example = ''
          tcp dport 9100 accept
        '';
        description = "nftables rules for new mesh connections and every UDP datagram in flows initiated by a peer, before checking the peer's `inbound` ports. What no rule decides and no peer's `inbound` allows is rejected.";
      };
      output = mkOption {
        type = types.lines;
        default = "";
        example = ''
          tcp dport 25 reject
        '';
        description = "nftables rules for what this workload sends over the mesh, which is allowed unless a rule decides otherwise.";
      };
    };
  };
}
