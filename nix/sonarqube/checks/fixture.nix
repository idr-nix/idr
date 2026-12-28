{
  top,
  ha ? true,
}: {
  lib,
  nodes,
  postgresqlFixture,
  ...
}: let
  inherit (postgresqlFixture) psk value;
  id = "770a00000001";
  password = "QualityCheck123!";
  server = {config, ...}: let
    pg = config.idr.postgresql-client.quality;
  in {
    imports = [
      top.self.modules.service.sonarqube
      nodes.alpha.system.services.orders.idr.postgresql.clients.quality.module
    ];
    idr.mesh = {
      inherit id;
      singleton.enable = ha;
    };
    idr.dataDirs.default.path = "/srv/quality";
    idr.sonarqube = {
      adminPassword = lib.mkIf (!ha) (value password);
      settings = {
        "sonar.jdbc.url" = "jdbc:postgresql://${pg.host}:${toString pg.port}/${pg.database}";
        "sonar.jdbc.username" = pg.user;
      };
      provision.projects.checkout = {
        name = "Checkout";
        visibility = "private";
        qualityGate =
          if ha
          then "Size"
          else "Sonar way";
      };
    };
  };
in {
  imports = [
    (lib.modules.importApply ../../postgresql/checks/fixture.nix {
      inherit top;
      gamma = ha;
    })
  ];
  defaults.virtualisation.memorySize = lib.mkOverride 40 4096;
  nodes =
    {
      alpha.system.services.orders = {
        imports = [postgresqlFixture.orders];
        idr.postgresql.clients.quality = {
          meshId = id;
          inherit psk;
        };
      };
      beta.system.services.quality = server;
    }
    // lib.optionalAttrs ha {gamma.system.services.quality = server;};
  _module.args.sonarFixture = {
    inherit id password;
    script = ''
      import shlex

      def admin_command(path, **fields):
          args = ["curl", "-fsS", "--max-time", "5", ${lib.optionalString (!ha) ''"-u", "admin:${password}", ''}"http://[::1]:9000" + path]
          for key, value in fields.items():
              args.extend(["--data-urlencode", f"{key}={value}"])
          return inside(shlex.join(args)${lib.optionalString ha ''+ f' --user "admin:$(cat {admin_file})"' ''}, "quality")

      def api(machine, path, **fields):
          return json.loads(machine.succeed(admin_command(path, **fields)) or "{}")
    '';
  };
}
