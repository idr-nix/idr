# What a client needs to reach a host member, as the member exports it.
{
  lib,
  top,
}: let
  inherit (lib) mkOption types;
  label = types.strMatching "[A-Za-z0-9_.-]+";
  field = type: description: mkOption {inherit type description;};
in
  types.submodule {
    imports = [./psk.nix];
    options = {
      cluster = field label "The etcd cluster's name.";
      member = field label "The member's name.";
      group = field label "The client group on the member.";
      serverAddress = field types.str "The member's IPv6 address inside WireGuard.";
      clientPort = mkOption {
        type = types.port;
        default = 2379;
        description = "TCP port on which etcd serves clients.";
      };
      publicKey = field types.str "The member's WireGuard public key for its clients.";
      wireguardPort = mkOption {
        type = types.port;
        default = 61011;
        description = "The member's UDP port for its clients' WireGuard traffic.";
      };
      registrationPort = mkOption {
        type = types.port;
        default = 61012;
        description = "The member's UDP port for registration.";
      };
      addresses = field (types.listOf types.str) "Addresses of the member's machine for idr.connectivity.";
      lan = mkOption {
        type = types.nullOr types.raw;
        default = null;
        description = "The LAN endpoint of the member's machine for idr.connectivity.";
      };
      workspaceAddress = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "The address of the member's machine as a local or lab VM for idr.connectivity.";
      };
      port = mkOption {
        type = types.port;
        default = 61009;
        description = "UDP port of idr.connectivity on the member's machine.";
      };
      psk = field top.idr-lib.types.secretSource "Source of the group's preshared key.";
    };
  }
