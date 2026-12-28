{
  config,
  lib,
  pkgs,
}: let
  inherit (config.idr) mesh network;
  automatic = rtc: (rtc.node_ip or "") == "" && !(rtc.use_external_ip or false);
in {
  inherit automatic;
  # Namespace addresses depend on the units that subscribe to secrets,
  # so apply them after finding secrets in the user's RTC settings.
  addressScript =
    if mesh.enable
    then
      builtins.readFile ../mesh/own-address.nu
      + ''
        def node-address [] { own-address ${lib.getExe' pkgs.iproute2 "ip"} }
      ''
    else ''
      def node-address [] { ${builtins.toJSON network.localAddresses.ipv6} }
    '';
  # Rewriting the DNS interface's candidate to the advertised IP leaves a
  # duplicate candidate. ICE can then send from the DNS address.
  defaults = rtc:
    lib.optionalAttrs (automatic rtc && !(rtc ? interfaces) && !(rtc ? ips)) {
      interfaces.includes =
        if mesh.enable
        then ["idr-mesh"]
        else ["idr-local"];
    };
}
