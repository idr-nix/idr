{lib}: let
  inherit (lib) types;
  ip = import ./addresses.nix {inherit lib;};
  port = types.ints.between 1 65535;
  ports = types.either port (types.submodule {
    options = {
      from = lib.mkOption {type = port;};
      to = lib.mkOption {type = port;};
    };
  });
  rule = types.submodule {
    options = {
      proto = lib.mkOption {type = types.enum ["udp" "tcp"];};
      port = lib.mkOption {
        type = types.addCheck ports (value: builtins.isInt value || value.from <= value.to);
        description = "Port number or inclusive port range.";
      };
    };
  };
in {
  inherit rule;
  rules = types.listOf rule;
  address = types.addCheck types.str ip.isUnicast;
  network = types.addCheck types.str (value: lib.hasInfix "/" value && ip.isNetwork value);
  meshId = types.strMatching "[a-f0-9]{12}";
}
