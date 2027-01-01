# What the add-ons' module offers for some settings, with the waves as
# bootstrap gets them, for checks that run no bootstrap service with them.
{
  top,
  lib,
  pkgs,
}: settings: let
  evaluated = lib.evalModules {
    class = "service";
    specialArgs.systemdPackage = pkgs.systemd;
    modules = [
      top.self.modules.service.kubernetes-addons
      {
        options.idr.kubernetes-bootstrap.infrastructure = lib.mkOption {type = lib.types.listOf lib.types.raw;};
        config.idr.kubernetes-addons = settings;
      }
    ];
  };
  inherit (evaluated.config) idr;
in
  idr.kubernetes-addons // {inherit (idr.kubernetes-bootstrap) infrastructure;}
