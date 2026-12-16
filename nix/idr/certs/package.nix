{
  pkgs,
  certs,
}: let
  # umask is process-wide. Other parallel issuers and SOPS keep 0077.
  webroot = pkgs.writers.writeNu "lego-webroot" ''
    def --wrapped main [...args] {
      umask rwxr-xr-x | ignore
      exec ${pkgs.lib.getExe' pkgs.lego "lego"} ...$args
    }
  '';
  manifest = pkgs.writers.writeJSON "idr-certificates.json" certs;
in
  pkgs.writers.writeNuBin "idr-update-certs" {
    makeWrapperArgs = [
      "--set"
      "IDR_CERTS_FILE"
      manifest
      "--set"
      "IDR_LEGO_WEBROOT"
      webroot
      "--prefix"
      "PATH"
      ":"
      (pkgs.lib.makeBinPath [pkgs.lego pkgs.sops pkgs.gitMinimal pkgs.coreutils pkgs.openssl])
    ];
  } ''
    source ${../../scripts}/idr-update-certs.nu
  ''
