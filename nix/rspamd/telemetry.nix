top: {
  config,
  lib,
  ...
}: let
  cfg = config.idr.rspamd;
  controllerIn = files: lib.filterAttrs (_: value: value != null) (files."worker-controller.inc" or {});
  controller = controllerIn cfg.local // controllerIn cfg.override;
  runs = let
    count = controller.count or 1;
  in
    (controller.enabled or true) == true && lib.isInt count && count > 0;
  # Both names set the same upstream field. Requiring every configured list to
  # admit the address holds whichever one takes effect. Maps and secrets are
  # unreadable here and admit nothing.
  accessLists = lib.attrValues (lib.getAttrs (lib.filter (name: controller ? ${name}) ["secure_ip" "trusted_ips"]) controller);
  admitted = address:
    lib.all (lib.any (entry: top.idr-lib.ip.isNetwork entry && top.idr-lib.ip.contains entry address)) (map lib.toList accessLists);
  address = lib.findFirst admitted null ["127.0.0.1" "::1"];

  own = ''source=${builtins.toJSON config.systemd.unitName},endpoint="rspamd"'';
  rules.IdrRspamdScansSlow = {
    # The average covers the latest 31 scans and keeps its value while idle.
    # As the increase looks back no further than `for`, neither a single burst
    # nor scans from before a restart can fire the alert.
    expr = "rspamd_scan_time_average{${own}} > 4 and increase(rspamd_scanned_total{${own}}[10m]) >= 31";
    for = "10m";
    annotations.summary = "Recent scans by Rspamd {{ $labels.source }} on {{ $labels.machine }} take over four seconds on average. Check its DNS resolvers, other network services and CPU load.";
  };
in {
  _class = "service";
  key = toString ./telemetry.nix;

  config.idr.telemetry = lib.mkIf (config.idr.telemetry.collecting && runs && address != null) {
    metrics.rspamd = {
      format = "prometheus";
      tcp = {
        inherit address;
        port = cfg.controllerPort;
      };
    };
    alerts.idr-rspamd.rules = lib.mapAttrsRecursive (_: lib.mkDefault) rules;
  };
}
