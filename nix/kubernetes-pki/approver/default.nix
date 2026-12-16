{
  lib,
  buildGoModule,
  kubernetes,
}: let
  pname = "idr-kubelet-serving-approver";
in
  buildGoModule {
    inherit pname;
    inherit (kubernetes) version src;
    vendorHash = null;
    postPatch = ''
      cp -r ${../../kubernetes-enrollment/registry} pkg/idrenrollment
      install -Dm644 ${./main.go} cmd/${pname}/main.go
      install -m644 ${./enrollment.go} cmd/${pname}/enrollment.go
    '';
    subPackages = ["cmd/${pname}"];
    env.CGO_ENABLED = 0;
    ldflags = ["-s" "-w"];
    doCheck = false;

    meta = {
      description = "Approve exact kubelet CSRs against trusted IDR worker identities";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
      mainProgram = pname;
    };
  }
