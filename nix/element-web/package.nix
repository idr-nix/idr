# Element Web's release, a static site with Element Call in widgets/element-call.
# It has no config.json: whoever serves it adds one.
{
  lib,
  stdenvNoCC,
  fetchurl,
}:
stdenvNoCC.mkDerivation (final: {
  pname = "element-web";
  version = "1.12.38";
  src = fetchurl {
    url = "https://github.com/element-hq/element-web/releases/download/v${final.version}/element-v${final.version}.tar.gz";
    hash = "sha256-7NJJJNpsOaTSvXPsiFX3EDBkNbtXhwWXb7joyAceEzw=";
  };

  dontConfigure = true;
  dontBuild = true;
  installPhase = ''
    runHook preInstall
    cp -r . "$out"
    runHook postInstall
  '';
  dontFixup = true;

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    grep -Fx "v${final.version}" "$out/version"
    test -f "$out/index.html"
    test -f "$out/widgets/element-call/index.html"
    runHook postInstallCheck
  '';

  meta = {
    description = "Matrix client for the web";
    homepage = "https://element.io";
    changelog = "https://github.com/element-hq/element-web/releases/tag/v${final.version}";
    license = lib.licenses.agpl3Only;
    sourceProvenance = [lib.sourceTypes.binaryBytecode];
    platforms = lib.platforms.all;
  };
})
