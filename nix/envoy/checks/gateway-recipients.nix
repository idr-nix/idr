# A local gateway becomes a recipient of the SOPS inputs it reads. A gateway
# in another project must be listed on the inputs in the source project.
{
  top,
  lib,
  system,
}: let
  project = ./fixtures/recipients-project;
  role = project + "/nix/role/app";
  machine = name: id: defaultSopsFile: {
    config = {
      networking.hostName = name;
      idr.preset.base = {
        enable = true;
        inherit id defaultSopsFile;
        sopsRecipientMachines = [];
      };
    };
  };
  gateway = machine "gateway-host" "cccccccccccc" ./fixtures/gateway-host.json;
  hostWith = services:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
          idr.mesh.etcd.main = {
            ipv6Prefix = "fdb4:cb46:0ef1";
            endpoint = "http://localhost:2379";
          };
          system.services = services;
        }
      ];
    })
    .config;
  appHost = recipients:
    hostWith {
      app = {
        imports = [top.self.modules.service.envoy-gateways];
        idr.mesh.id = "222222222222";
        process.argv = ["true"];
        idr.envoy.gateways.public = {
          id = "333333333333";
          psk = top.idr-lib.secretFrom "declared" {
            sopsFile = role + "/psk.enc.json";
            key = "psk";
          };
          ingress.certificates = [
            (top.idr-lib.secretFrom "tls-app" {
              sopsFile = role + "/certs.enc.json";
              generate.acme = {
                domains = ["app.example.test"];
                email = "operator@example.test";
              };
              recipientMachines = recipients.recipientMachines or [];
            }).certificate
          ];
        };
        idr.envoy.gateways.external = {
          id = "444444444444";
          psk = {
            sopsFile = role + "/psk.enc.json";
            key = "psk";
            generate.wireguard.psk = true;
          };
          egress.secrets.api-key = {
            template = "Bearer $KEY";
            secrets.KEY = {
              template = "$RAW";
              secrets.RAW.previousOf =
                {
                  sopsFile = role + "/api-key.enc.json";
                  key = "key";
                }
                // recipients;
            };
          };
        };
      };
    };
  unlisted = appHost {};
  localGateway = hostWith {
    egress = {
      imports = [unlisted.system.services.app.idr.envoy.gateways.external.module];
      idr.mesh.id = "444444444444";
    };
  };
  # One PSK written in place for several clients of one peer, as a module
  # with a list of clients takes it.
  severalClients = hostWith {
    app = {config, ...}: {
      imports = [top.self.modules.service.mesh];
      options.clients = lib.mkOption {type = lib.types.attrsOf top.idr-lib.types.secret;};
      config = {
        clients = lib.genAttrs ["first" "second"] (_: {
          sopsFile = role + "/psk.enc.json";
          key = "psk";
          generate.wireguard.psk = true;
        });
        idr.mesh = {
          id = "222222222222";
          peers."555555555555".psk = lib.mkMerge (lib.attrValues config.clients);
        };
        process.argv = ["true"];
      };
    };
  };
  rulesFor = host:
    (top.inputs.flake-parts.lib.mkFlake {
        inputs = {
          self = {
            outPath = toString project;
            nixosConfigurations.app-host = lib.recursiveUpdate (machine "app-host" "bbbbbbbbbbbb" (project + "/nix/machine/app-host/secrets.enc.json")) {
              config.idr.secrets-sops-files = host.idr.secrets-sops-files;
            };
          };
          inherit (top.inputs) nixpkgs;
        };
      } ({config, ...}: {
        imports = [
          (lib.modules.importApply ../../idr/sops/flake-module.nix top)
          (lib.modules.importApply ../../idr/certs/flake-module.nix top)
          (lib.modules.importApply ../../idr/roles/flake-module.nix top)
        ];
        systems = [];
        idr.meta.roles.app.id = "a1b2c3d4e5f6";
        # A certificate that no machine of the project uses.
        idr.secrets.tls-issued = {
          sopsFile = role + "/issued.enc.json";
          generate.acme = {
            domains = ["issued.example.test"];
            email = "operator@example.test";
          };
          recipientMachines = [gateway];
        };
        flake.rules = config.idr.sops.creation_rules;
      }))
    .rules;
  key = file: (lib.importJSON file).ssh_host_ed25519_key_age_pub_unencrypted;
  rule = file: recipients: {
    priority = 1;
    rule = {
      path_regex = "^nix\\/role\\/app\\/${lib.escape ["-"] (lib.escapeRegex file)}$";
      age = recipients;
    };
  };
  rules = rulesFor (appHost {recipientMachines = [gateway];});
  keyRule = rule "api-key.enc.json";
  generated = service: peer: map (request: request.generate) (top.idr-lib.secretGenerationRequests service.idr.mesh.peers.${peer}.psk.source);
  plain = source: !(source ? previousOf || source ? retainFor);
in
  lib.assertMsg (plain unlisted.system.services.app.idr.envoy.gateways.external.psk
    && plain (top.idr-lib.secretSourceOf localGateway.system.services.egress.idr.mesh.peers."222222222222".psk))
  "An ordinary shared PSK must not require the other project to understand retention."
  && lib.assertMsg (generated unlisted.system.services.app "444444444444"
    == [{wireguard.psk = true;}]
    && generated localGateway.system.services.egress "222222222222" == [{wireguard.psk = true;}]) "Both machines must ask for a PSK written in place with the same generator."
  && lib.assertMsg (generated severalClients.system.services.app "555555555555" == [{wireguard.psk = true;}]) "A peer that takes one PSK written in place for several clients must still ask for its generator."
  && lib.assertMsg (builtins.elem (rule "certs.enc.json" [(key ./fixtures/gateway-host.json)]) rules) "A gateway's certificate must be readable by the machines its declaration lists, and only them."
  && lib.assertMsg (builtins.elem (keyRule [(key ./fixtures/gateway-host.json)]) rules) "A nested gateway input must be readable by an explicitly listed machine of another project."
  && lib.assertMsg (lib.all (entry: entry.rule.path_regex != (keyRule []).rule.path_regex) (rulesFor unlisted)) "An unlisted external gateway must not add a sharing rule for the nested input."
  && lib.assertMsg (builtins.elem (keyRule [(key (project + "/nix/machine/app-host/secrets.enc.json"))]) (rulesFor localGateway)) "A gateway in the source project must be a recipient of a nested input without listing recipientMachines."
  && lib.assertMsg (builtins.elem (rule "issued.enc.json" [(key ./fixtures/gateway-host.json)]) rules) "A certificate must be readable by the machines its declaration lists, also when no machine of its project uses it."
