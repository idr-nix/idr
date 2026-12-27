# What a machine exports as idr.connectivity.lan.endpoint and another trusts.
{lib, ...}: let
  inherit (lib) mkOption types;
  # The program derives the same ID (IDR.LAN.Identity).
  idOf = publicKey: builtins.substring 0 32 (builtins.hashString "sha256" "idr-lan-discovery:${publicKey}");
in
  types.submodule ({config, ...}: {
    options = {
      publicKey = mkOption {
        type = types.strMatching "[A-Za-z0-9+/]{43}=";
        description = "The Ed25519 public key that proves the machine's identity, in base64.";
      };
      id = mkOption {
        type = types.str;
        default = idOf config.publicKey;
        defaultText = lib.literalMD "derived from `publicKey`";
        readOnly = true;
        description = "The name that the machine answers to on the local network. It changes with the key and says nothing about the machine.";
      };
      retainFor = mkOption {
        type = types.ints.unsigned;
        default = 172800;
        description = "Seconds for which the machines that trust this one accept its previous key after they learn a new one.";
      };
    };
  })
