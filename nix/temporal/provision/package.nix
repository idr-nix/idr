{
  buildGoModule,
  lib,
  temporal,
}:
# Use the server's own generated gRPC clients and search attribute rules.
buildGoModule {
  pname = "idr-temporal-provision";
  inherit (temporal) version src;
  vendorHash = null;
  postPatch = ''
    ln -s ${temporal.goModules} vendor
    mkdir cmd/idr-temporal-provision
    cp ${./src}/*.go cmd/idr-temporal-provision/
  '';
  subPackages = ["cmd/idr-temporal-provision"];
  doCheck = false;
  env.CGO_ENABLED = 0;
  ldflags = ["-s" "-w"];
  meta = {
    mainProgram = "idr-temporal-provision";
    description = "Reconcile Temporal namespaces and search attributes";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
