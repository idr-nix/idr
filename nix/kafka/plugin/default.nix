# The mesh principal builder and the applier of declared topics and ACLs,
# built against the Kafka that the brokers run, with its own JDK.
{
  lib,
  stdenvNoCC,
  jdk17_headless,
  kafka,
}:
stdenvNoCC.mkDerivation {
  pname = "idr-kafka-plugin";
  inherit (kafka) version;
  src = lib.fileset.toSource {
    root = ./.;
    fileset = ./src;
  };
  nativeBuildInputs = [(kafka.jre or jdk17_headless)];
  buildPhase = ''
    runHook preBuild
    javac --release 17 -Xlint:all -cp '${kafka}/libs/*' -d classes $(find src -name '*.java')
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    mkdir -p "$out/share/java"
    jar --create --file "$out/share/java/idr-kafka.jar" -C classes .
    runHook postInstall
  '';
  meta.platforms = lib.platforms.linux;
}
