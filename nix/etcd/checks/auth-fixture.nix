{
  top,
  authority ? false,
}: {
  lib,
  etcdTrust,
  ...
}: let
  controller = {config, ...}: {
    idr.secrets = lib.genAttrs ["root-password" "application-password"] (_: {
      sopsFile = ./fixtures/initial.enc.json;
      format = "json";
    });
    idr.etcd.clusters.main.rbac = {
      endpoints = map (name: {domain = "etcd-${name}.example.test";}) ["alpha" "beta" "gamma"];
      caCert = etcdTrust;
      rootPassword = config.idr.secrets.root-password;
      roles = {
        application.permissions = [
          {
            target = "/application/";
            prefix = true;
            access = "readwrite";
          }
        ];
        audit.permissions = [
          {target = "/status";}
          {
            target = {
              from = "/range/a";
              to = "/range/z";
            };
          }
          {
            target = "/write-only";
            access = "write";
          }
        ];
        retired.permissions = [
          {
            target = "/retired/";
            prefix = true;
            access = "readwrite";
          }
        ];
      };
      users = {
        application = {
          password = config.idr.secrets.application-password;
          roles = ["application" "audit"];
        };
        retired = {
          password = config.idr.secrets.application-password;
          roles = ["retired"];
        };
      };
    };
  };
in {
  imports = [(lib.modules.importApply ./fixture.nix {inherit top authority;})];
  _module.args.etcdController = controller;
  nodes.alpha = controller;
}
