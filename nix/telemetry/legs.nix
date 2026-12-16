# Push sockets pass traffic between namespaces over TCP. For pulls only
# the collector's scrape gateway can open the Unix sockets to the proxies.
{
  plan,
  hardening,
  mkSocketProxy,
}: {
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
  in
    mkSocketProxy {
      # A listener follows its namespaces without keeping either alive.
      socket = {
        enable = enabled;
        wantedBy = lib.optionals enabled (["multi-user.target"] ++ creators namespaces);
        after = creators namespaces;
        partOf = creators namespaces;
        unitConfig.ConditionPathExists = namespaces;
        socketConfig = lib.optionalAttrs (leg.kind == "pull") {
          SocketGroup = "idr-telemetry-pulls";
          SocketMode = "0660";
          RemoveOnStop = true;
        };
      };
      inherit (leg) before;
      unit = leg.name;
      description = describe leg;
      listenNamespace =
        if leg.kind == "pull"
        then null
        else leg.socketNamespace;
      connectNamespace = leg.proxyNamespace;
      listen =
        if leg.kind == "pull"
        then [leg.socketPath]
        else leg.listen;
      command = "${proxy} ${lib.optionalString (leg.kind == "pull") "--exit-idle-time=90s "}${leg.destination}";
      serviceConfig = {
        IPAddressDeny = "any";
        IPAddressAllow = leg.address;
      };
    };
in {
  imports = [(lib.modules.importApply ./scrape.nix {inherit plan hardening;})];
  config.systemd = {
    sockets = lib.listToAttrs (map (leg: lib.nameValuePair leg.name (units leg).socket) plan.legs);
    services = lib.listToAttrs (map (leg: lib.nameValuePair leg.name (units leg).service) plan.legs);
  };
}
