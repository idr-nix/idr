# libjwt, the JWT library that pg_oauth_validator validates tokens
# with, as a static archive linked into the module alone, as its releases
# are built.
{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  pkg-config,
  jansson,
  openssl,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "libjwt-static";
  version = "3.3.3";
  src = fetchFromGitHub {
    owner = "benmcollins";
    repo = "libjwt";
    tag = "v${finalAttrs.version}";
    hash = "sha256-qXf9vAJziNTjS0t9x95GvApUqfAkGMS5RlUD6HpcQOU=";
  };
  nativeBuildInputs = [cmake pkg-config];
  buildInputs = [jansson openssl];
  cmakeFlags = [
    "-DCMAKE_POSITION_INDEPENDENT_CODE=ON"
    "-DBUILD_SHARED_LIBS=OFF"
    "-DCMAKE_INSTALL_LIBDIR=lib"
    "-DEXCLUDE_DEPRECATED=ON"
    "-DWITH_GNUTLS=OFF"
    "-DWITH_JSON_C=OFF"
    "-DWITH_LIBCURL=OFF"
    "-DWITH_MBEDTLS=OFF"
    "-DWITH_TESTS=OFF"
  ];
  meta = {
    description = "JWT library, as a static archive";
    homepage = "https://github.com/benmcollins/libjwt";
    license = lib.licenses.mpl20;
    platforms = lib.platforms.linux;
  };
})
