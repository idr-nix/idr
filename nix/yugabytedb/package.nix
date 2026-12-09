{
  lib,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
  bash,
  libgcc,
  perl,
}: let
  version = "2026.1.3.2-b1";
  release = lib.head (lib.splitString "-" version);
  series = lib.versions.majorMinor release;
  pname = "yugabyte_${lib.replaceStrings ["."] ["_"] series}";
  sources = lib.mapAttrs (_: {
    arch,
    hash,
  }:
    fetchurl {
      url = "https://software.yugabyte.com/releases/${release}/yugabyte-${version}-${arch}.tar.gz";
      inherit hash;
    }) {
    x86_64-linux = {
      arch = "linux-x86_64";
      hash = "sha256-INVg2vpLoHUI7xwK2VoDrKbVXjxkD1MvnW85Md0Sznw=";
    };
    aarch64-linux = {
      arch = "el8-aarch64";
      hash = "sha256-K0nk+z8f23VJZhYqDyVVqCUESZut8i0q0CUkoFBhnVg=";
    };
  };
  inherit (stdenvNoCC.hostPlatform) system;
in
  stdenvNoCC.mkDerivation {
    inherit pname version;
    src = sources.${system} or (throw "YugabyteDB is not available for ${system}.");

    nativeBuildInputs = [autoPatchelfHook];
    buildInputs = [bash libgcc perl];
    strictDeps = true;

    dontConfigure = true;
    dontBuild = true;
    dontStrip = true;
    dontPatchELF = true;
    autoPatchelfFlags = ["--preserve-origin"];

    installPhase = ''
      runHook preInstall

      # YugabyteDB finds its PostgreSQL binaries, libraries and catalog files next
      # to the daemon. Preserve the release layout and expose the workload tools.
      bundle="$out/libexec/yugabytedb"
      mkdir -p "$bundle" "$out/bin"
      cp -a . "$bundle/"
      # The release archive also carries the separately licensed YB
      # Controller. The database package must not redistribute it.
      rm -f "$bundle"/share/ybc-*.tar.gz

      # This script only writes optional FIPS configuration into the release tree.
      # yugabyted skips it when absent. fips_install.sh accepts a writable directory.
      rm "$bundle/bin/post_install.sh"

      for program in yb-master yb-tserver yb-admin yb-ts-cli ysqlsh; do
        ln -s "../libexec/yugabytedb/bin/$program" "$out/bin/$program"
      done
      for program in ysql_dump ysql_dumpall; do
        ln -s "../libexec/yugabytedb/postgres/bin/$program" "$out/bin/$program"
      done

      # The native daemons and administration tools do not use the
      # distribution's Python launchers, shell, or maintenance scripts.
      rm -f "$bundle/bin/"{yugabyted,yb-ctl,ycqlsh,cqlsh}
      rm -rf "$bundle/"{pylib,python}
      find "$bundle" -name '*.py' -delete

      runHook postInstall
    '';

    doInstallCheck = stdenvNoCC.buildPlatform.canExecute stdenvNoCC.hostPlatform;
    installCheckPhase = ''
      runHook preInstallCheck

      # The daemons require /sys/devices/system/cpu even for --version.
      "$out/bin/ysqlsh" --version

      runHook postInstallCheck
    '';

    passthru = lib.mapAttrs' (system: lib.nameValuePair "src-${system}") sources;

    meta = {
      description = "Distributed SQL database with PostgreSQL and Cassandra-compatible APIs";
      homepage = "https://www.yugabyte.com/yugabytedb/";
      changelog = "https://docs.yugabyte.com/stable/releases/ybdb-releases/v${series}/#v${release}";
      license = lib.licenses.asl20;
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
      platforms = lib.attrNames sources;
      mainProgram = "yb-admin";
    };
  }
