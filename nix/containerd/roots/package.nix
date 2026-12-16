{
  mkDerivation,
  base,
  bytestring,
  containers,
  directory,
  filelock,
  filepath,
  idr-agda-setup,
  lib,
  process,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-containerd-roots";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    base
    bytestring
    containers
    directory
    filelock
    filepath
    process
    text
    unix
  ];
  description = "Keep the Nix closures of surviving containerd shims";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-containerd-roots";
}
