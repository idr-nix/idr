{
  top,
  lib,
  pkgs,
  tempo,
}: {
  instance,
  runtimeName ? instance,
  settings,
  meshAddress ? false,
}: let
  configFile = "/run/${runtimeName}/config.json";
  settingsFile = top.idr-lib.secretSettings {
    inherit pkgs settings;
    name = runtimeName;
  };
  configureAddress = pkgs.writers.writeNu "idr-tempo-address" (builtins.readFile ../mesh/own-address.nu + builtins.readFile ./mesh-address.nu);
  ip = lib.getExe' pkgs.iproute2 "ip";
in {
  inherit (settingsFile) secrets restartTargets;
  verified =
    if pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then
      pkgs.runCommand "${runtimeName}-settings.json" {} ''
        ${tempo} -config.file=${settingsFile.placeholders} -config.verify=true -config.verify-errors-only=true
        cp ${settingsFile.placeholders} $out
      ''
    else settingsFile.placeholders;

  argv = [tempo "-config.file=${configFile}"];
  serviceConfig = {
    Type = "exec";
    User = instance;
    StateDirectory = instance;
    StateDirectoryMode = "0700";
    WorkingDirectory = "/var/lib/${instance}";
    RuntimeDirectory = [runtimeName];
    LoadCredential = settingsFile.credentials;
    ExecStartPre = [(settingsFile.render configFile)] ++ lib.optional meshAddress "${configureAddress} ${ip} ${configFile}";
    # Tempo's JSON library generates executable code on CPUs with AVX2.
    MemoryDenyWriteExecute = false;
    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
  };
}
