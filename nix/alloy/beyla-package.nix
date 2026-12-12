# Grafana Beyla's release, the one that nixpkgs' grafana-alloy embeds.
{
  lib,
  stdenv,
  fetchurl,
  path,
}: let
  arch =
    {
      x86_64-linux = "amd64";
      aarch64-linux = "arm64";
    }
    .${
      stdenv.hostPlatform.system
    }
    or (throw "Beyla is released for x86_64-linux and aarch64-linux only.");
  release = (lib.importJSON "${path}/pkgs/by-name/gr/grafana-alloy/beyla.json").${arch};
in
  stdenv.mkDerivation {
    pname = "beyla";
    version = lib.removePrefix "v" (lib.elemAt (builtins.match ".*/download/([^/]+)/.*" release.url) 0);
    src = fetchurl {inherit (release) url hash;};
    sourceRoot = ".";
    # A static Go program, which keeps its eBPF objects in its data.
    dontStrip = true;
    dontPatchELF = true;
    installPhase = ''
      runHook preInstall
      install -D --mode=0555 beyla $out/bin/beyla
      runHook postInstall
    '';
    meta = {
      description = "eBPF-based auto-instrumentation of HTTP and gRPC services";
      homepage = "https://github.com/grafana/beyla";
      license = lib.licenses.asl20;
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
      platforms = ["x86_64-linux" "aarch64-linux"];
      mainProgram = "beyla";
    };
  }
