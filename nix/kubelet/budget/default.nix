{
  lib,
  buildGoModule,
  kubernetes,
}: let
  pname = "idr-kubelet-budget";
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
      description = "Check kubelet drop-ins and sum the system reservation with Kubernetes' own quantity and merge patch libraries";
      platforms = lib.platforms.linux;
      mainProgram = pname;
    };
  }
