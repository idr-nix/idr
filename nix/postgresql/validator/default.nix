# pg_oauth_validator of proddata/pg_oauth: validates OAuth access tokens for
# PostgreSQL 18's oauth authentication offline, as RFC 9068 JWTs, with the
# issuer, audience, token type, scopes and signature that the cluster and its
# rules require. libjwt and Jansson are linked in statically, as upstream's
# releases do.
{
  lib,
  callPackage,
  fetchFromGitHub,
  postgresql,
  postgresqlBuildExtension,
  pkg-config,
  jansson,
  openssl,
  curl,
}: let
  janssonStatic = jansson.overrideAttrs (old: {
    cmakeFlags =
      (old.cmakeFlags or [])
      ++ [
        "-DCMAKE_POSITION_INDEPENDENT_CODE=ON"
        "-DJANSSON_BUILD_SHARED_LIBS=OFF"
        "-DJANSSON_WITHOUT_TESTS=ON"
      ];
    doCheck = false;
  });
  libjwt = callPackage ./libjwt.nix {jansson = janssonStatic;};
in
  postgresqlBuildExtension (finalAttrs: {
    pname = "pg_oauth_validator";
    version = "0.2.0";
    src = fetchFromGitHub {
      owner = "proddata";
      repo = "pg_oauth";
      tag = "v${finalAttrs.version}";
      hash = "sha256-i0YD3zulWX+RZXFEMA0zZiGtCPl2N4fDmqEDX/kWGa8=";
    };
    nativeBuildInputs = [pkg-config];
    passthru.libjwt = libjwt;
    buildInputs = [libjwt janssonStatic openssl curl];
    meta = {
      description = "OAuth access-token validator for PostgreSQL";
      homepage = "https://github.com/proddata/pg_oauth";
      license = lib.licenses.postgresql;
      platforms = postgresql.meta.platforms;
      broken = lib.versionOlder postgresql.version "18";
    };
  })
