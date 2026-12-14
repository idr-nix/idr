{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  dpkg,
  icu74,
  openssl,
  libpq,
  postgresql ? null,
}: let
  version = "1.2-0";
  gateway = postgresql == null;
  major =
    if gateway
    then "gateway"
    else lib.versions.major postgresql.version;
  arch =
    {
      x86_64-linux = "amd64";
      aarch64-linux = "arm64";
    }.${
      stdenv.hostPlatform.system
    };
  artifact =
    if gateway
    then "documentdb-gateway_${lib.replaceStrings ["-"] ["."] version}"
    else "postgresql-${major}-documentdb_${version}";
  hashes = builtins.fromJSON (builtins.readFile ./hashes.json);
  file = "ubuntu24.04-${artifact}_${arch}.deb";
in
  stdenv.mkDerivation {
    pname =
      if gateway
      then "documentdb-gateway"
      else "postgresql-${major}-documentdb";
    inherit version;
    src = fetchurl {
      url = "https://github.com/documentdb/documentdb/releases/download/v${version}/${file}";
      sha256 = hashes.${file};
    };
    nativeBuildInputs = [dpkg autoPatchelfHook];
    buildInputs = [openssl stdenv.cc.cc.lib libpq];
    dontUnpack = true;
    dontStrip = true;
    installPhase =
      ''
        dpkg-deb -x "$src" .
      ''
      + (
        if gateway
        then ''
          install -Dm755 usr/lib/documentdb-gateway/documentdb-gateway-daemon "$out/bin/documentdb-gateway"
          install -Dm644 etc/documentdb/gateway/SetupConfiguration.json "$out/share/documentdb/SetupConfiguration.json"
        ''
        else ''
          mkdir -p "$out/share"
          cp -r usr/lib/postgresql/${major}/lib "$out/lib"
          # Ubuntu's extension resolves ICU 74 through the server. Nixpkgs
          # PostgreSQL links a different ICU major.
          for so in "$out"/lib/*.so; do
            patchelf --add-needed "${lib.getLib icu74}/lib/libicui18n.so.74" "$so"
          done
          cp -r usr/share/postgresql/${major} "$out/share/postgresql"
        ''
      );
    meta = {
      license = lib.licenses.mit;
      platforms = ["x86_64-linux" "aarch64-linux"];
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
    };
  }
