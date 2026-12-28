{pkgs}: let
  compiler = pkgs.haskellPackages.ghcWithPackages (p:
    with p; [
      aeson
      async
      base64-bytestring
      bytestring
      containers
      directory
      filepath
      process
      stm
      temporary
      text
      time
      unix
    ]);
in
  pkgs.runCommand "idr-etcd-mesh-access" {
    nativeBuildInputs = [compiler (pkgs.lib.getBin pkgs.buildPackages.haskellPackages.Agda)];
  } ''
    mkdir -p "$out/bin"
    cp ${./access}/*.agda .
    agda --no-libraries --compile --ghc-dont-call-ghc --no-main -i. --compile-dir=. ForeignAccessPolicy.agda
    ghc -threaded -Wall -Werror=incomplete-patterns -i. -i${./access} -i${../mesh/src} -outputdir . -o "$out/bin/idr-etcd-mesh-access" ${./access}/Main.hs
  ''
