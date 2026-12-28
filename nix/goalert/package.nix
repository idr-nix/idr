{
  lib,
  stdenvNoCC,
  fetchurl,
  versionCheckHook,
}: let
  version = "0.35.0";
  sources = lib.mapAttrs (_: {
    arch,
    hash,
  }:
    fetchurl {
      url = "https://github.com/target/goalert/releases/download/v${version}/goalert-linux-${arch}.tgz";
      inherit hash;
    }) {
    x86_64-linux = {
      arch = "amd64";
      hash = "sha256-zoojurVxFj0dm5C3q5T6xLUj30T2aAxEX3AdBCjf6tY=";
    };
    aarch64-linux = {
      arch = "arm64";
      hash = "sha256-wBHbCBnv5mdVIEFW5Lpy11VrCyWInH1N1/6+44kEG+s=";
    };
  };
  inherit (stdenvNoCC.hostPlatform) system;
in
  stdenvNoCC.mkDerivation {
    pname = "goalert";
    inherit version;
    src = sources.${system} or (throw "GoAlert is not available for ${system}.");

    installPhase = ''
      runHook preInstall
      install -Dm755 bin/goalert "$out/bin/goalert"
      runHook postInstall
    '';

    nativeInstallCheckInputs = [versionCheckHook];
    versionCheckProgramArg = "version";
    doInstallCheck = stdenvNoCC.buildPlatform.canExecute stdenvNoCC.hostPlatform;

    passthru = lib.mapAttrs' (system: lib.nameValuePair "src-${system}") sources;

    meta = {
      description = "On-call scheduling, automated escalations and notifications";
      homepage = "https://goalert.me/";
      changelog = "https://github.com/target/goalert/releases/tag/v${version}";
      license = lib.licenses.asl20;
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
      platforms = lib.attrNames sources;
      mainProgram = "goalert";
    };
  }
