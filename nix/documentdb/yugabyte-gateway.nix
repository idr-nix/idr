{
  lib,
  rustPlatform,
  fetchgit,
  fetchurl,
  pkg-config,
  openssl,
  yugabytedb,
}: let
  version = lib.head (lib.splitString "-" yugabytedb.version);
  mapping = fetchurl {
    url = "https://raw.githubusercontent.com/yugabyte/yugabyte-db/v${version}/src/postgres/third-party-extensions/documentdb/pg_documentdb_core/include/utils/external_error_mapping.csv";
    sha256 = "b7afd46950ee7cd10f69ae6f2ca0b6746771294145cde667d56c4dd53e52a8e5";
  };
in
  rustPlatform.buildRustPackage {
    pname = "yugabyte-documentdb-gateway";
    inherit version;
    src = fetchgit {
      url = "https://github.com/yugabyte/yugabyte-db.git";
      tag = "v${version}";
      rootDir = "src/postgres/third-party-extensions/documentdb/pg_documentdb_gw";
      fetchSubmodules = false;
      hash = "sha256-j9baHhX15KGb//0ge5j4IfzRzQWXweVzN89/bnER+7s=";
    };
    cargoHash = "sha256-Pnwt0pK8IzeCBIZoC9l6Qec2iJ++X7+MZ4qLDXtRRa8=";
    nativeBuildInputs = [pkg-config];
    buildInputs = [openssl];
    passthru.errorMapping = mapping;
    postPatch = ''
      rm .cargo/config.toml
      ln -s "$PWD" ../pg_documentdb_gw
      install -Dm644 ${mapping} ../pg_documentdb_core/include/utils/external_error_mapping.csv
    '';
    postInstall = "mv $out/bin/documentdb_gateway $out/bin/documentdb-gateway";
    # End-to-end tests need a running YSQL server.
    doCheck = false;
    # Keep platform discovery independent of the version from the package set.
    meta.description = "DocumentDB gateway for YugabyteDB";
    meta.platforms = ["x86_64-linux" "aarch64-linux"];
  }
