# Push sockets pass traffic between namespaces over TCP. For pulls only
# the collector's scrape gateway can open the Unix sockets to the proxies.
{plan}: {
  config,
  lib,
  ...
}: let
  cfg = config.idr.telemetry;
  proxy = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd";
  creators = namespaces: map (namespace: cfg.namespaces.${namespace}.unit) (lib.filter (namespace: cfg.namespaces ? ${namespace}) namespaces);
  describe = leg:
    if leg.kind == "pull"
    then "Telemetry of ${leg.source}: the collector's connections to ${leg.destination}"
    else "Telemetry of ${leg.source}: ${leg.carries} to the collector";
  units = leg: let
    namespaces = lib.unique (lib.filter (namespace: namespace != null) [leg.socketNamespace leg.proxyNamespace]);
    enabled = lib.all (unit: config.systemd.services.${lib.removeSuffix ".service" unit}.enable or true) (creators namespaces);
    # A listener follows its namespaces without keeping either alive.
    lifetime = {
      enable = enabled;
      wantedBy = lib.optionals enabled (["multi-user.target"] ++ creators namespaces);
      after = creators namespaces;
      partOf = creators namespaces;
      unitConfig.ConditionPathExists = namespaces;
    };
  in
    import ../network/socket.nix {inherit config lib;} {
      inherit lifetime;
      inherit (leg) before destination;
      unit = leg.name;
      description = describe leg;
      from =
        if leg.kind == "pull"
        then null
        else leg.socketNamespace;
      to = leg.proxyNamespace;
      listen =
        if leg.kind == "pull"
        then [leg.socketPath]
        else leg.listen;
      socketConfig = lib.optionalAttrs (leg.kind == "pull") {
        SocketGroup = "idr-telemetry-pulls";
        SocketMode = "0660";
        RemoveOnStop = true;
      };
      command = "${proxy} ${lib.optionalString (leg.kind == "pull") "--exit-idle-time=90s "}${leg.destination}";
      serviceConfig = {
        IPAddressDeny = "any";
        IPAddressAllow = leg.address;
        SystemCallErrorNumber = "EPERM";
        SystemCallFilter = ["@system-service" "~@privileged"];
      };
    };
in {
  imports = [(lib.modules.importApply ./scrape.nix {inherit plan;})];
  config.systemd = {
    sockets = lib.listToAttrs (map (leg: lib.nameValuePair leg.name (units leg).socket) plan.legs);
    services = lib.listToAttrs (map (leg: lib.nameValuePair leg.name (units leg).service) plan.legs);
  };
}
