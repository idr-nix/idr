# What only evaluation tells of a workload's tokens: which hosts leave the
# mesh through its egress, how the token's unit joins the workload and its
# main unit, the refusals that the machine's tokens share, that the
# machine's own tokens keep starting as they did, and the alerts of both.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    secret = name: {
      path = "/run/test-secrets/${name}";
      group = "keys";
      reloadTarget = "test-${name}.target";
      restartTarget = "test-${name}.target";
    };
    psk = {
      exec = "printf psk";
      secrets = {};
    };
    withHost = host: workload:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules = [
          host
          {
            imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets oidc-tokens telemetry;};
            idr.mesh = {
              enable = true;
              etcd.main = {
                ipv6Prefix = "fd00:1234:5678";
                endpoint = "http://main.etcd.internal:1023";
                username = "mesh";
                password.exec = "printf password";
              };
            };
            idr.oidc-tokens.ci = {
              issuer = "https://auth.example.test";
              clientId = "ci";
              clientSecret = secret "ci-client";
              files.token.template = "$ACCESS_TOKEN";
            };
            system.services.farm = {config, ...}: {
              imports = [top.self.modules.service.oidc-tokens workload];
              idr.mesh.id = "888888888888";
              idr.mesh.peers."aaaaaaaaaaaa" = {
                inherit psk;
                names = ["*.inner.example.test"];
              };
              idr.envoy.gateways.outbound = {
                id = "999999999999";
                inherit psk;
              };
              idr.oidc-tokens = {
                outside = {
                  issuer = "https://auth.example.test/";
                  clientId = "farm";
                  clientSecret = secret "farm-client";
                  egress = "outbound";
                  files.token.template = "$ACCESS_TOKEN";
                };
                # Another peer keeps this issuer in the mesh.
                inside = {
                  issuer = "https://id.inner.example.test/realms/farm";
                  clientId = "farm";
                  clientSecret = secret "farm-client";
                  egress = "outbound";
                  files.token.template = "$ACCESS_TOKEN";
                };
                login = {
                  issuer = "https://id.inner.example.test/realms/farm";
                  clientId = "farm";
                  grant = "device_code";
                  files.netrc.template = "machine cache.example.test login farm password $ID_TOKEN";
                };
              };
              # The main unit reads the token only when it starts.
              idr.secrets-restarts = [config.idr.oidc-tokens.outside.files.token.restartTarget];
              process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
            };
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "/dev/null";
              fsType = "ext4";
            };
            system.stateVersion = "26.11";
          }
        ];
      })
      .config;
    machine = withHost {};
    failing = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
    refused = workload: needle: lib.any (lib.hasInfix needle) (failing (machine workload));

    collision = withHost {
      idr.secrets.oidc-token-ci.template = "separate";
      idr.secrets.oidc-writer-ci.template = "separate";
    } {};
    shared = withHost {
      idr.secrets.shared = {
        template = "shared";
        group = "keys_oidc-token-ci";
      };
      idr.oidc-tokens.ci.files.second.template = "Bearer $ACCESS_TOKEN";
    } {};
    valid = machine {};
    farm = valid.system.services.farm;
    units = valid.systemd.services;
    token = units.farm-oidc-token-outside;
    file = farm.idr.oidc-tokens.outside.files.token;
    writer = top.idr-lib.secretGroup "farm-oidc-writer-outside";

    monitored = host: withHost {imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;}) host];};
    loginAlert.idr-oidc-logins.rules.IdrOidcLoginPending.enable = true;
    alerting = monitored {
      system.services.tokenless = {
        imports = [top.self.modules.service.oidc-tokens];
        process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
      };
    } {};
    # Other tokens than on the machine above, and the login alerts.
    reminding = monitored {
      idr.oidc-tokens.user = {
        issuer = "https://auth.example.test";
        clientId = "user";
        grant = "device_code";
        files.token.template = "$ID_TOKEN";
      };
      idr.telemetry.sources.idr-oidc-tokens.alerts = loginAlert;
    } {idr.telemetry.alerts = loginAlert;};
    # The groups as the rulers get them, with their enabled rules.
    alertGroups = config: source:
      lib.filterAttrs (name: _: lib.hasPrefix "idr-oidc-" name)
      config.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.${source}.alerts;
    alertNames = config: source: lib.mapAttrs (_: group: map (rule: rule.alert) group.group.rules) (alertGroups config source);
    scoped = source: prefix:
      lib.all (group: lib.all (rule: lib.hasInfix ''source="${source}"'' rule.expr && lib.hasInfix prefix rule.expr) group.group.rules)
      (lib.attrValues (alertGroups reminding source));
    alertVerification =
      lib.findFirst (check: check.name == "idr-telemetry-alerts-logql")
      (throw "A machine that collects must check the LogQL alerts of its tokens.")
      reminding.system.checks;
  in {
    checks.oidc-tokens-evaluation = assert lib.assertMsg (failing valid == []) "valid: ${builtins.toJSON (failing valid)}";
    assert lib.assertMsg (farm.idr.envoy.gateways.outbound.egress.hosts == ["auth.example.test:443"]) "egress: ${builtins.toJSON farm.idr.envoy.gateways.outbound.egress.hosts}";
    # The token's unit is the workload's, with the client's secret alone,
    # and the main unit waits for its first token.
    assert token.serviceConfig.NetworkNamespacePath == "/run/idr-mesh-netns/farm/namespace";
    assert token.unitConfig.StopWhenUnneeded;
    assert token.serviceConfig.Type == "notify" && token.serviceConfig.DynamicUser;
    assert token.serviceConfig.LoadCredential == ["client-secret:/run/test-secrets/farm-client"];
    assert !(units.farm.serviceConfig ? LoadCredential);
    assert lib.all (unit: lib.elem unit units.farm.wants && lib.elem unit units.farm.after) ["farm-oidc-token-outside.service" "farm-oidc-token-inside.service" "farm-oidc-token-login.service"];
    assert units.farm-oidc-token-login.serviceConfig.StateDirectory == "farm-oidc-token-login";
    # A changed client secret restarts the token's unit, and the main
    # unit only with a token.
    assert lib.elem {
      service = "farm-oidc-token-outside";
      target = "test-farm-client.target";
    }
    valid.idr.secrets-restarts;
    assert !lib.any (entry: entry.service == "farm" && entry.target == "test-farm-client.target") valid.idr.secrets-restarts;
    # The files are the workload's secrets, which root and their group read
    # in a directory that only the token's unit writes.
    assert file.path == "/run/farm-oidc-token-outside/token";
    assert valid.idr.secrets.svc-farm--oidc-token-outside-token.path == file.path;
    assert file.group == farm.idr.oidc-tokens.outside.group && token.serviceConfig.Group == file.group;
    assert valid.users.groups ? ${file.group} && valid.users.groups ? ${writer};
    assert failing shared == [];
    assert lib.all (name: lib.any (lib.hasInfix name) (failing collision)) ["keys_oidc-token-ci" "keys_oidc-writer-ci"];
    assert lib.elem "farm-oidc-files-outside.service" token.requires;
    assert units.farm-oidc-files-outside.serviceConfig.Group == writer;
    assert units.farm-oidc-files-outside.serviceConfig.RuntimeDirectory == "farm-oidc-token-outside";
    assert lib.elem "idr-oidc-token-ci.service" valid.idr.telemetry.sources.idr-oidc-tokens.units;
    assert lib.elem "farm-oidc-renewed-outside.path" valid.idr.telemetry.helperUnits.farm;
    assert valid.systemd.paths.farm-oidc-renewed-outside.pathConfig.PathChanged == "/run/farm-oidc-token-outside/.renewed";
    assert valid.idr.secrets-restarted.${file.restartTarget} == ["farm.service"];
    # The machine's own token starts with the machine, without waiting.
    assert !(units.idr-oidc-token-ci.serviceConfig ? Type) && lib.elem "multi-user.target" units.idr-oidc-token-ci.wantedBy;
    assert units.idr-oidc-token-ci.serviceConfig.LoadCredential == ["client-secret:/run/test-secrets/ci-client"];
    assert refused {idr.oidc-tokens.outside.files.token.template = lib.mkForce "$ID_TOKEN";} "no ID token for $ID_TOKEN";
    assert refused {idr.oidc-tokens.outside.clientSecret = lib.mkForce null;} "needs clientSecret";
    assert refused {idr.oidc-tokens.outside.files.token.exec = pkgs.writers.writeNu "token" "$env.ACCESS_TOKEN";} "either template or exec";
    # The gateway that egress names is one of the workload's.
    assert !(builtins.tryEval (builtins.deepSeq (machine {idr.oidc-tokens.outside.egress = lib.mkForce "missing";}).system.services.farm.idr.envoy.gateways null)).success;
    # Without a collector or a token there are no alerts.
    assert valid.idr.telemetry.sources.idr-oidc-tokens.alerts == {};
    assert !lib.any (lib.hasPrefix "idr-oidc-") (lib.attrNames farm.idr.telemetry.alerts);
    assert alertGroups alerting "tokenless" == {};
    # Machines with different tokens share the same groups.
    assert lib.all (source:
      alertNames alerting source
      == {idr-oidc-tokens = ["IdrOidcTokenFailing"];}
      && alertNames reminding source
      == {
        idr-oidc-logins = ["IdrOidcLoginPending"];
        idr-oidc-tokens = ["IdrOidcTokenFailing"];
      }
      && (alertGroups alerting source).idr-oidc-tokens == (alertGroups reminding source).idr-oidc-tokens) ["idr-oidc-tokens" "farm"];
    # Each rule reads the units of its own source's tokens.
    assert scoped "idr-oidc-tokens" "idr-oidc-token-";
    assert scoped "farm" "farm-oidc-token-";
      pkgs.runCommand "oidc-tokens-evaluation" {
        # lokitool checks both rules of both sources.
        alerts = alertVerification;
      } "touch $out";
  };
}
