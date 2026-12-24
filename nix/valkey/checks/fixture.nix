# Valkey's checks build on the mesh fixture: alpha runs etcd, and the checks
# place the Valkey service and its application. Every secret is a fixed
# test value that protects only test data.
{top}: {
  lib,
  config,
  meshFixture,
  ...
}: let
  pkgs = config.node.pkgs;
  inherit (pkgs.stdenv.hostPlatform) system;
  # A secret source that the application's machine can provide too.
  value = text: {
    exec = "printf %s ${lib.escapeShellArg text}";
    secrets = {};
  };
in {
  imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
  _module.args.valkeyFixture = {
    inherit value;
    psk = value meshFixture.psk;
    # An application's service that only waits, for commands run in it.
    application = {
      process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
      systemd.service.serviceConfig.DynamicUser = true;
    };
    # The mesh's fixture has alpha and beta; a third machine joins it so.
    gamma = {
      idr.mesh = {
        publicAddresses = ["192.168.1.3"];
        etcd.main = {
          username = "mesh-gamma";
          password = value "public-test-mesh-gamma";
        };
      };
    };
    script = ''
      import json

      # valkey-cli in the application's workload, with the user and the
      # password file that its client module gives.
      def in_app(machine, command, service="shop"):
          return f'nsenter --target "$(systemctl show {service}.service --property=MainPID --value)" --mount --net -- {command}'

      def app_cli(machine, client, command, extra=""):
          return in_app(machine, f'env VALKEYCLI_AUTH="$(cat {client["password"]})" valkey-cli --no-auth-warning -h {client["host"]} --user {client["user"]} --raw {extra} {command}')

      def admin(machine, command, service="orders", sentinel=False):
          flag = "--sentinel " if sentinel else ""
          return machine.succeed(f"idr-valkey-cli {service} {flag}--raw {command}").strip()

      # Lose the machine mid-write, without a graceful handover. Flush
      # the guest's pending disk writes to keep this failure separate
      # from a torn AOF, which Valkey refuses to load.
      def crash(machine, *services):
          machine.succeed("systemctl freeze " + " ".join(f"{name}.service" for name in services) + " && sync")
          machine.crash()

      def dump(machine, service="orders"):
          machine.execute(f"journalctl -u {service}.service -u {service}-join.service -u {service}-sentinel.service --no-pager -n 80 >&2; idr-mesh status | jq -c '.workloads[\"{service}\"]' >&2")
    '';
  };

  defaults = {
    environment.systemPackages = [top.self.packages.${system}.valkey top.self.packages.${system}.idr-valkey-cli pkgs.jq pkgs.util-linux];
    virtualisation.memorySize = lib.mkForce 1536;
  };
}
