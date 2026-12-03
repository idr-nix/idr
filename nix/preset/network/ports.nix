{lib}: let
  inherit (lib) mkOption types;
  ports = description:
    mkOption {
      type = types.either (types.ints.between 1 65535) (types.submodule {
        options = {
          from = mkOption {
            type = types.ints.between 1 65535;
            description = "First port of the range.";
          };
          to = mkOption {
            type = types.ints.between 1 65535;
            description = "Last port of the range.";
          };
        };
      });
      example = {
        from = 50000;
        to = 60000;
      };
      inherit description;
    };
  proto = description:
    mkOption {
      type = types.enum ["tcp" "udp"];
      inherit description;
    };
  range = port:
    if lib.isInt port
    then {
      from = port;
      to = port;
    }
    else port;
  # A port, or a range of ports, in nftables.
  portText = port:
    if lib.isInt port
    then toString port
    else "${toString port.from}-${toString port.to}";
  overlap = a: b: a.proto == b.proto && (range a.port).from <= (range b.port).to && (range b.port).from <= (range a.port).to;
  disjoint = entries:
    entries
    == []
    || !(lib.any (overlap (lib.head entries)) (lib.tail entries)) && disjoint (lib.tail entries);
in {
  inherit ports proto range portText disjoint overlap;
  publish = mkOption {
    type = types.listOf (types.submodule {
      options = {
        proto = proto "Transport protocol of the published port.";
        port = ports "Port or range forwarded to the same port on the receiving service.";
        sources = mkOption {
          type = types.listOf types.nonEmptyStr;
          default = [];
          example = ["203.0.113.0/24" "2001:db8::/32"];
          description = "Addresses or networks that may connect to the port; any when empty.";
        };
      };
    });
    default = [];
    example = [
      {
        proto = "tcp";
        port = 443;
      }
    ];
    description = "Ports of the uplink addresses to forward to this service. Connections from other machines keep their client address.";
  };
}
