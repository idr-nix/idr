{
  lib,
  buildGoModule,
  goose,
}:
# Goose exposes session locking through its Go API. Build the runner with
# the same drivers and module dependencies as the CLI that validates the SQL.
buildGoModule {
  pname = "idr-goose";
  inherit (goose) version src;
  vendorHash = null;
  proxyVendor = true;
  postConfigure = ''
    export GOPROXY=file://${goose.goModules}
  '';
  postPatch = ''
    mkdir cmd/idr-goose
    cp cmd/goose/driver_*.go cmd/idr-goose/
    cp ${./main.go} cmd/idr-goose/main.go
  '';
  subPackages = ["cmd/idr-goose"];
  ldflags = ["-s" "-w" "-X=main.version=${goose.version}"];
  meta = {
    description = "Apply SQL migrations with the Goose provider";
    inherit (goose.meta) license;
    mainProgram = "idr-goose";
    platforms = lib.platforms.linux;
  };
}
