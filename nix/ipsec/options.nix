{
  lib,
  top,
}: let
  inherit (lib) types;
  inherit (top.idr-lib) ip;
in {
  rules = types.listOf top.idr-lib.types.portRule;
  address = top.idr-lib.types.unicastAddress;
  network = types.addCheck types.str (value: lib.hasInfix "/" value && ip.isNetwork value);
  meshId = types.strMatching "[a-f0-9]{12}";
}
