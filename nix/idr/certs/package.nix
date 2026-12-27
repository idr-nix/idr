{
  pkgs,
  certs,
}: let
  lego = pkgs.lego.overrideAttrs (old: {
    patches = (old.patches or []) ++ [./lego-register-existing-key.patch];
  });
  # umask is process-wide. Other parallel issuers and SOPS keep 0077.
  webroot = pkgs.writers.writeNu "lego-webroot" ''
    def --wrapped main [...args] {
      umask rwxr-xr-x | ignore
      exec ${pkgs.lib.getExe' lego "lego"} ...$args
    }
  '';
  compiler = pkgs.haskellPackages.ghcWithPackages (p: with p; [aeson bytestring containers crypton directory filepath process temporary time]);
  privatePKI = pkgs.runCommand "idr-private-pki" {nativeBuildInputs = [compiler];} ''
    mkdir -p "$out/bin"
    ghc -Wall -Werror -i${./pki} -outputdir . -o "$out/bin/idr-private-pki" ${./pki}/Main.hs
  '';
  manifest = pkgs.writers.writeJSON "idr-certificates.json" certs;
in
  pkgs.writers.writeNuBin "idr-update-certs" {
    makeWrapperArgs = [
      "--set"
      "IDR_PRIVATE_PKI"
      "${privatePKI}/bin/idr-private-pki"
      "--set"
      "IDR_CERTS_FILE"
      manifest
      "--set"
      "IDR_LEGO_WEBROOT"
      webroot
      "--prefix"
      "PATH"
      ":"
      (pkgs.lib.makeBinPath [lego pkgs.sops pkgs.gitMinimal pkgs.coreutils pkgs.openssl pkgs.libidn2])
    ];
  } ''
    source ${../../scripts}/idr-update-certs.nu
  ''
