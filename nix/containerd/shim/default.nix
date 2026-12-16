# The runtime adapter builds against the containerd source and vendored
# modules of the daemon it serves, so that both use the same shim code.
{
  lib,
  stdenv,
  containerd,
}:
stdenv.mkDerivation {
  pname = "containerd-shim-idr";
  inherit (containerd) version src;
  nativeBuildInputs = [containerd.go];
  env = {
    CGO_ENABLED = "0";
    GOFLAGS = "-mod=vendor -trimpath";
    GOPROXY = "off";
    GOTOOLCHAIN = "local";
  };
  buildPhase = ''
    runHook preBuild
    export HOME="$TMPDIR" GOCACHE="$TMPDIR/go-cache"
    mkdir -p cmd/containerd-shim-idr-v2
    cp ${./main.go} cmd/containerd-shim-idr-v2/main.go
    go build -ldflags "-s -w" -o containerd-shim-idr-v2 ./cmd/containerd-shim-idr-v2
    runHook postBuild
  '';
  installPhase = ''
    install -D containerd-shim-idr-v2 "$out/bin/containerd-shim-idr-v2"
  '';
  meta = {
    description = "Runc shim for ID-mapped Pod mounts on isolated workers and shared Nix snapshots on the host";
    mainProgram = "containerd-shim-idr-v2";
    platforms = lib.platforms.linux;
  };
}
