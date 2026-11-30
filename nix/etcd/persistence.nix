# What members and clients keep of replaced certificate authorities must
# survive a reboot: a member its signatures on the newer ones, a client the
# authorities that members still use.
top: {
  config,
  lib,
  options,
  ...
}: let
  cfg = config.idr.etcd;
in {
  config = lib.mkIf cfg.enable (lib.optionalAttrs (options.environment ? persistence) {
    environment.persistence = lib.mkIf (config.idr.preset.impermanence.enable or false) {
      ${config.idr.preset.impermanence.persistDir or "/persist"}.directories =
        map (directory: {
          inherit directory;
          user = "root";
          group = "root";
          mode = "0755";
        })
        ["/var/lib/idr-etcd-tls" "/var/lib/idr-etcd-trust"];
    };
  });
}
