{
  lib,
  stdenvNoCC,
  fetchurl,
  unzip,
  jdk21,
}:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "sonarqube";
  version = "26.12.0.136340";

  src = fetchurl {
    url = "https://binaries.sonarsource.com/Distribution/sonarqube/sonarqube-${finalAttrs.version}.zip";
    hash = "sha256-pDTvsL45km+KUNDAYYDpdG61MvSKPhB3Q07QVkuKks4=";
  };

  nativeBuildInputs = [unzip];
  installPhase = ''
    runHook preInstall
    test -f lib/sonar-application-${finalAttrs.version}.jar
    cp -r . "$out"
    runHook postInstall
  '';
  passthru.jdk = jdk21;

  meta = {
    description = "SonarQube Community Build server";
    homepage = "https://www.sonarsource.com/products/sonarqube/";
    platforms = ["x86_64-linux" "aarch64-linux"];
    sourceProvenance = [lib.sourceTypes.binaryBytecode lib.sourceTypes.binaryNativeCode];
    license = [
      lib.licenses.lgpl3Only
      lib.licenses.elastic20
      {
        fullName = "Sonar Source-Available License";
        url = "https://www.sonarsource.com/license/ssal/";
        free = false;
      }
    ];
  };
})
