{
  lib,
  buildPackages,
  buildGoModule,
  kubernetes,
}: let
  pname = "idr-kubernetes-enrollment";
  policy =
    buildPackages.runCommand "enrollment-policy.go" {
      LC_ALL = "C.UTF-8";
      nativeBuildInputs = [(lib.getBin buildPackages.haskellPackages.Agda) buildPackages.ghc];
    } ''
      cp ${./policy}/*.agda .
      agda --no-libraries --compile --ghc-flag=-O0 Generate.agda
      ./Generate > "$out"
    '';
in
  buildGoModule {
    inherit pname;
    # The approver compares the exact client-go encoding from this source.
    inherit (kubernetes) version src;
    vendorHash = null;
    postPatch = ''
      mkdir cmd/${pname}
      cp ${./program}/*.go cmd/${pname}/
      cp ${policy} cmd/${pname}/policy.go
      cp -r ${./registry} pkg/idrenrollment
    '';
    passthru = {inherit policy;};
    subPackages = ["cmd/${pname}"];
    env.CGO_ENABLED = 0;
    ldflags = ["-s" "-w"];
    doCheck = false;
    meta = {
      description = "Enroll named IDR mesh workers in Kubernetes";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
      mainProgram = pname;
    };
  }
