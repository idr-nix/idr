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
  configureAddress = pkgs.writers.writeNu "idr-tempo-address" (builtins.readFile ./mesh-address.nu);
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
    DynamicUser = true;
    User = instance;
    StateDirectory = instance;
    StateDirectoryMode = "0700";
    WorkingDirectory = "/var/lib/${instance}";
    RuntimeDirectory = runtimeName;
    UMask = "0077";
    LoadCredential = settingsFile.credentials;
    ExecStartPre = [(settingsFile.render configFile)] ++ lib.optional meshAddress "${configureAddress} ${ip} ${configFile}";
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHome = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectProc = "invisible";
    LockPersonality = true;
    # Tempo's JSON library generates executable code on CPUs with AVX2.
    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
    SystemCallErrorNumber = "EPERM";
    SystemCallFilter = ["@system-service" "~@cpu-emulation" "~@debug" "~@keyring" "~@memlock" "~@obsolete" "~@privileged" "~@setuid"];
  };
}
