{
  buildGoModule,
  lib,
  gatus,
}:
# Use the server's configuration parser, key normalization and database drivers.
buildGoModule {
  pname = "idr-gatus-guard";
  inherit (gatus) version src;
  vendorHash = null;
  postPatch = ''
    ln -s ${gatus.goModules} vendor
    mkdir -p cmd/idr-gatus-guard
    cp ${./main.go} cmd/idr-gatus-guard/main.go
  '';
  subPackages = ["cmd/idr-gatus-guard"];
  doCheck = false;
  env.CGO_ENABLED = 0;
  ldflags = ["-s" "-w"];
  meta = {
    mainProgram = "idr-gatus-guard";
    description = "Check Gatus configuration against stored monitor history";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
