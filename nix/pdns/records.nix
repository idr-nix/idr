_: {lib, ...}: let
  inherit (import ./record-sets.nix {inherit lib;}) record;
in {
  _class = "service";
  key = toString ./records.nix;
  options.idr.dns.records = lib.mkOption {
    type = lib.types.attrsOf record;
    default = {};
    description = "Public DNS records this service offers for explicit import by a zone owner.";
  };
}
