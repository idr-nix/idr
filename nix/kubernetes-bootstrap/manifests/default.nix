{
  lib,
  buildGoModule,
  kubernetes,
}: let
  pname = "idr-kubernetes-manifests";
in
  buildGoModule {
    inherit pname;
    inherit (kubernetes) version src;
    vendorHash = null;
    postPatch = ''
      install -Dm644 ${./main.go} cmd/${pname}/main.go
    '';
    subPackages = ["cmd/${pname}"];
    env.CGO_ENABLED = 0;
    ldflags = ["-s" "-w"];
    doCheck = false;
    meta = {
      description = "Decode Kubernetes manifest streams using the pinned API machinery";
      license = lib.licenses.mit;
      mainProgram = pname;
    };
  }
