top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.documentdb-yugabytedb = pkgs.testers.runNixOSTest ({
      nodes,
      meshFixture,
      yugabytedbFixture,
      ...
    }: let
      inherit (yugabytedbFixture) psk names;
      value = text: {
        exec = "printf %s ${lib.escapeShellArg text}";
        secrets = {};
      };
    in {
      name = "documentdb-yugabytedb";
      imports = [(lib.modules.importApply ../yugabytedb/checks/fixture.nix {inherit top;})];
      nodes.alpha.system.services = lib.genAttrs names (_: {
        imports = [top.self.modules.service.documentdb];
        idr.yugabytedb.settings = lib.genAttrs ["master" "tserver"] (_: {minloglevel = 1;});
        idr.mesh.tls.caSecret = value "public-test-passphrase";
        idr.documentdb = {
          backend = "yugabytedb";
          allowPreview = true;
          clients.messages = {
            meshId = "777777777777";
            inherit psk;
            access = "clusterAdmin";
            password = value "Example_Test12345!";
          };
        };
      });
      nodes.beta.system.services.reader = {
        imports = [nodes.alpha.system.services.db-1.idr.documentdb.clients.messages.module];
        idr.mesh.id = "777777777777";
        process.argv = [(lib.getExe' pkgs.pkgsLinux.coreutils "sleep") "infinity"];
        systemd.service.serviceConfig.DynamicUser = true;
      };
      testScript =
        meshFixture.script
        + yugabytedbFixture.script
        + ''
          start_cluster()
          beta.wait_for_unit("reader.service")
          url="${nodes.beta.system.services.reader.idr.documentdb-client.messages.url}"
          # A single writer creates the collection before concurrent upserts.
          command=inside("${lib.getExe' pkgs.pkgsLinux.mongosh "mongosh"} '" + url + "' -u messages -p 'Example_Test12345!' --quiet --eval 'db.events.insertOne({x:1})'", "reader")
          beta.wait_until_succeeds("timeout 20 " + command, timeout=300)
          beta.succeed(inside("env NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt ${import ../mongodb/driver pkgs.pkgsLinux} '" + url + "' messages ${nodes.beta.system.services.reader.idr.documentdb-client.messages.password.path} events", "reader"))
        '';
    });
  };
}
