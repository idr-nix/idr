{
  lib,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
  versionCheckHook,
}: let
  version = "1.7.0";
  # Every system's release binary is fetched on the current one, so that
  # nix-update can update all hashes from one machine.
  sources = lib.mapAttrs (_: {
    arch,
    hash,
  }:
    fetchurl {
      url = "https://github.com/agentgateway/agentgateway/releases/download/v${version}/agentgateway-linux-${arch}";
      inherit hash;
    }) {
    x86_64-linux = {
      arch = "amd64";
      hash = "sha256-Gy/AGi3inKETu7Yli1yuex6zxyQHHAnWh6RJEy8vQvg=";
    };
    aarch64-linux = {
      arch = "arm64";
      hash = "sha256-hXJKFdyfUXn7bi/YWwui1P6lbdKJq7i/j++tw76ouJ4=";
    };
  };
  inherit (stdenvNoCC.hostPlatform) system;
in
  stdenvNoCC.mkDerivation {
    pname = "agentgateway";
    inherit version;
    src = sources.${system} or (throw "agentgateway is not available for ${system}.");

    nativeBuildInputs = [autoPatchelfHook];
    strictDeps = true;

    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      runHook preInstall
      install -D -m755 "$src" "$out/bin/agentgateway"
      runHook postInstall
    '';

    nativeInstallCheckInputs = [versionCheckHook];
    versionCheckProgramArg = "-V";
    doInstallCheck = true;

    # src-<system> for every system, updated with nix-update --custom-dep.
    passthru = lib.mapAttrs' (system: lib.nameValuePair "src-${system}") sources;

    meta = {
      description = "Gateway for LLM providers, MCP servers and agents";
      homepage = "https://agentgateway.dev";
      changelog = "https://github.com/agentgateway/agentgateway/releases/tag/v${version}";
      license = lib.licenses.asl20;
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
      platforms = lib.attrNames sources;
      mainProgram = "agentgateway";
    };
  }
