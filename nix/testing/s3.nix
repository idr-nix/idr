# A modular service for checks: an S3 endpoint on the mesh, backed by a
# directory, which stands in for the object storage that a backend uses. The
# buckets exist from the start, and the root user's keys are public test values.
# A check imports it by path:
#
#   system.services.s3 = lib.modules.importApply ../../testing/s3.nix {
#     inherit top;
#     meshId = "5e5e00000001";
#     psk = {exec = "printf %s ...";};
#     buckets = ["chunks"];
#     clients = ["10c100000001"];
#   };
#
# Clients reach it at http://<meshId>.mesh:7070 with accessKey and secretKey.
{
  top,
  meshId,
  psk,
  buckets ? [],
  clients ? [],
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  port = 7070;
  accessKey = "public-test-access";
  secretKey = "public-test-secret";
  state = "/var/lib/${config.systemd.unitName}";
in {
  imports = [top.self.modules.service.mesh];
  idr.mesh = {
    id = meshId;
    peers = lib.genAttrs clients (_: {
      inherit psk;
      inbound = [
        {
          proto = "tcp";
          inherit port;
        }
      ];
    });
    healthChecks.ready.tcp.port = port;
  };
  process.argv = [
    (lib.getExe pkgs.versitygw)
    "--access"
    accessKey
    "--secret"
    secretKey
    "--port"
    "[::]:${toString port}"
    "posix"
    "--sidecar"
    "${state}/metadata"
    "${state}/buckets"
  ];
  systemd.service.serviceConfig = {
    DynamicUser = true;
    StateDirectory = config.systemd.unitName;
    ExecStartPre = map (bucket: "${pkgs.coreutils}/bin/mkdir -p ${state}/buckets/${bucket} ${state}/metadata") buckets;
  };
}
