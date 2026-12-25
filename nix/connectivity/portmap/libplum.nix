{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
}:
stdenv.mkDerivation {
  pname = "libplum";
  # The release lacks fixes for memory errors that a device on the local
  # network could trigger.
  version = "0.6.0-unstable-2026-11-29";
  src = fetchFromGitHub {
    owner = "paullouisageneau";
    repo = "libplum";
    rev = "08f1749963440668e17fc205b36d62885b0e2d82";
    hash = "sha256-Hh3PiT9mYf9gt++POKDaaK8WjP0R819Zlh5E6RZDJPY=";
  };
  nativeBuildInputs = [cmake];
  cmakeFlags = [
    # idr-portmap wraps the library's socket calls at link time.
    (lib.cmakeBool "BUILD_SHARED_LIBS" false)
    (lib.cmakeBool "PLUM_NO_EXAMPLE" true)
  ];
  meta = {
    description = "Port mapping client for PCP, NAT-PMP and UPnP-IGD";
    homepage = "https://github.com/paullouisageneau/libplum";
    license = lib.licenses.mpl20;
    platforms = lib.platforms.linux;
  };
}
