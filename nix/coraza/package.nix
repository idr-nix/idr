{
  lib,
  buildGoModule,
}:
buildGoModule {
  pname = "idr-coraza";
  version = "0.1.0";
  src = ./processor;
  vendorHash = "sha256-mHXX4EnfH2FvwPyD4cO98240+afGMNTeHhaHStPZQ48=";
  subPackages = ["."];
  env.CGO_ENABLED = 0;
  ldflags = ["-s" "-w"];
  postInstall = ''
    mv "$out/bin/processor" "$out/bin/idr-coraza"
  '';

  meta = {
    description = "Coraza external processor for IDR HTTP gateways";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-coraza";
  };
}
