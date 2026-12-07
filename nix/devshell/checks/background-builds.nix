_: {...}: {
  perSystem = {
    lib,
    pkgs,
    ...
  }: let
    deferredTool = pkgs.callPackage ../../idr/devshell/deferred-tool.nix {};
    coldTool = pkgs.runCommand "cold-doc-tool" {} ''
      echo "The documentation tool was built before invocation" >&2
      exit 1
    '';
    launcher = deferredTool "cold-doc-tool" coldTool;
    launcherClosure = pkgs.closureInfo {rootPaths = [launcher];};
  in {
    checks.background-builds =
      pkgs.runCommand "background-builds" {
        nativeBuildInputs = with pkgs; [nushell coreutils daemonize execline flock] ++ lib.optional stdenv.hostPlatform.isLinux procps;
      } ''
        test -x ${launcher}/bin/cold-doc-tool
        test -s ${launcherClosure}/registration
        nu -n --no-std-lib --no-history ${./fixtures/background-builds.nu} ${../../scripts/idr-build-background.nu}
        touch "$out"
      '';
  };
}
