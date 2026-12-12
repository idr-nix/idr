# PostgreSQL's checks build on the mesh fixture: alpha runs etcd, and the
# machines run members of the cluster `orders` and its clients.
{top}: {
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
  # etcd's member certificate comes from an authority that idr-update-certs
  # made, as it does on real machines: Patroni's Python client refuses the
  # mesh fixture's older authority, which lacks a key usage.
  authority = ../../devshell/checks/fixtures/etcd/authority.enc.json;
  trust = top.idr-lib.certificateAuthority "etcd-ca" authority;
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
    };
    idr.postgresql = {
      package = lib.mkDefault pkgs.postgresql_18;
      etcd.password = value "etcd-orders-password";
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
  imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
  _module.args.postgresqlFixture = {
    inherit psk value client orders;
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

      def metrics(machine):
          return machine.succeed("cat /var/lib/postgresql-orders/metrics.prom")

      def dump(machine):
          machine.execute("journalctl -u orders.service -u orders-apply.service -u orders-backup.service --no-pager -n 60 >&2")
    '';
  };

  nodes.alpha = {
    idr.etcd.clusters.main = {
      instances.alpha = {
        ca = top.idr-lib.certificate {
          name = "etcd-ca";
          sopsFile = authority;
        };
        cert = lib.mkForce null;
        certKey = lib.mkForce null;
      };
      rbac.caCert = lib.mkForce trust;
    };
  };

  defaults = {
    imports = [top.self.modules.nixos.postgresql];
    idr.etcd.proxy.main.caCert = lib.mkForce trust;
    environment.systemPackages = [top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-postgresql pkgs.postgresql_18 pkgs.util-linux];
    virtualisation.memorySize = lib.mkForce 1536;
  };
}
