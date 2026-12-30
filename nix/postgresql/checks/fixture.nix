# The host cluster runs mesh discovery. A separate mesh service holds
# Patroni's state, including when the PostgreSQL primary fails over.
{
  top,
  gamma ? false,
}: {
  lib,
  config,
  meshFixture,
  ...
}: let
  pkgs = config.node.pkgs;
  psk = {exec = "printf %s ${meshFixture.psk}";};
  # A secret source of a fixed value; these protect only test data.
  value = text: {
    exec = "printf %s ${lib.escapeShellArg text}";
    secrets = {};
  };
  storeId = "edcdedcdedcd";
  storePort = 12379;
  # A client workload that only waits, for commands run in it.
  client = {
    process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
    systemd.service.serviceConfig.DynamicUser = true;
  };
  # The cluster's service, with what a role gives it, and the test's timing.
  orders = {
    imports = [top.self.modules.service.postgresql];
    idr.mesh = {
      id = "666666666666";
      peers."666666666666".psk = psk;
      peers.${storeId}.psk = psk;
    };
    idr.postgresql = {
      package = lib.mkDefault pkgs.postgresql_18;
      etcd = {
        meshId = storeId;
        port = storePort;
      };
      # A new replica copies the leader without waiting minutes for a
      # spread checkpoint, as after the databases' creation.
      patroni.settings.postgresql.basebackup = [{checkpoint = "fast";}];
      # Fail over within seconds.
      patroni.dynamic = {
        ttl = 20;
        loop_wait = 5;
        retry_timeout = 5;
      };
    };
  };
in {
  imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top gamma;})];
  _module.args.postgresqlFixture = {
    inherit psk value client orders storeId storePort;
    script = ''
      import json
      import shlex

      # psql in a client's workload, with the environment that its unit has;
      # without `sql`, for a command that the caller completes.
      def client(service, sql=None):
          pid = f"\"$(systemctl show {service}.service --property=MainPID --value)\""
          command = (
              f"nsenter --target {pid} --mount --net -- env $(tr '\\0' '\\n' < /proc/{pid}/environ | grep '^PG') "
              f"psql -XAtq -v ON_ERROR_STOP=1"
          )
          return command if sql is None else f"{command} -c {shlex.quote(sql)}"

      # psql through the wrapper, as postgres.
      def query(machine, sql, database="postgres"):
          return machine.succeed(f"idr-postgresql orders -XAtq -v ON_ERROR_STOP=1 -d {database} -c {shlex.quote(sql)}").strip()

      def patroni(machine, path="/cluster"):
          return json.loads(machine.succeed(inside(f"curl --silent --fail --max-time 3 'http://[::1]:${toString (import ../api-port.nix)}{path}'", "orders")))

      # /patroni can report primary before bootstrap has acquired the leader lock.
      def leads(machine):
          try:
              return patroni(machine, "/primary")["role"] == "primary"
          except Exception:
              return False

      def dump(machine):
          machine.execute("journalctl -u orders.service -u orders-apply.service -u orders-backup.service --no-pager -n 60 >&2")
    '';
  };

  nodes.alpha.system.services.orders-store = {
    imports = [top.self.modules.service.etcd];
    idr.dataDirs.default.path = "/srv/orders-store";
    idr.mesh = {
      id = storeId;
      instanceName = "alpha";
      peers."666666666666" = {
        inherit psk;
        inbound.s3 = {
          proto = "tcp";
          port = storePort;
        };
      };
    };
    idr.etcd = {
      mode = "mesh";
      members = ["alpha"];
      clusterToken = "orders-store";
      clientPort = storePort;
      initialClusterState = "new";
    };
  };

  defaults = {
    environment.systemPackages = [top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-postgresql pkgs.postgresql_18 pkgs.util-linux];
    virtualisation.memorySize = lib.mkForce 1536;
  };
}
