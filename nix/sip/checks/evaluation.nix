# What evaluation alone shows of an application and its gateway.
#
# An application's project lists the SOPS files that only its gateways read,
# with the machines of other projects that read them, so that a gateway of
# another project can decrypt them. A gateway may send to a trunk over UDP on
# a port below 1024, also to one that it does not register at.
{
  top,
  lib,
  system,
}: let
  source = key: {
    sopsFile = ../../mesh/checks/fixtures/rbac-project/nix/machine/mesh-host/mesh-etcd.enc.json;
    inherit key;
    recipientMachines = ["the gateway's machine"];
  };
  evaluate = office:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        ({config, ...}: {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
          idr.mesh.etcd.main = {
            ipv6Prefix = "fd5a:1c3e:9b27";
            endpoint = "http://localhost:2379";
          };
          system.services.voice = {
            imports = [
              top.self.modules.service.mesh
              top.self.modules.service.sip
              {
                idr.sip.gateways.main = {
                  trunks.disabled.host = "disabled.test";
                  clients.disabled = {
                    domain = "closed.test";
                    sources = top.idr-lib.allNetworks;
                  };
                };
              }
            ];
            idr.mesh.id = "222222222222";
            # The stand-ins also send SIP from other ports than the application's,
            # where the gateway's later answers reach them.
            idr.mesh.firewall.input = "udp dport 5062-5099 accept";
            # The stand-ins' media ports: those of sipp, LiveKit and baresip.
            idr.sip.mediaPorts = {
              from = 6000;
              to = 40999;
            };
            process.argv = ["/bin/true"];
            idr.sip.gateways.main = {
              id = "444444444444";
              psk = source "psk";
              trunks.carrier = {
                host = "192.0.2.1";
                port = 506;
                transport = "udp";
                domain = "carrier.test";
                sources = ["192.0.2.1"];
              };
              trunks.provider = {
                host = "sip.provider.example";
                direction = "outbound";
              };
              trunks.disabled.enable = false;
              clients.office = {domain = "office.test";} // office;
              clients.disabled.enable = false;
              authentication = {
                username = "voice";
                password = source "password";
              };
            };
          };
          system.services.gateway = {
            imports = [top.self.modules.service.mesh config.system.services.voice.idr.sip.gateways.main.module];
            idr.mesh.id = "444444444444";
            idr.network.links.physical.publish.sip-media.sources = ["198.51.100.0/24"];
            idr.sip.gateway.recovery = {
              key = {exec = "printf %s test-only-shared-key-for-recovering-calls";};
              store = {
                id = "555555555555";
                port = 6381;
                psk = {exec = "printf %s test-only-store-psk";};
              };
            };
          };
          system.services.calls.imports = [config.system.services.gateway.idr.sip.gateway.recovery.store.module];
        })
      ];
    })
    .config;
  config = evaluate {sources = ["192.0.2.0/24"];};
  acceptsClient = office: let
    groups = (evaluate office).system.services.voice.idr.sip.gateways.main.clients;
  in
    (builtins.tryEval (builtins.deepSeq groups true)).success;
  listed = map (entry: {inherit (entry) file recipientMachines;}) config.idr.secrets-recipients;
  inherit (config.system.services) calls gateway;
  app = gateway.idr.sip.gateway.apps."222222222222";
in
  lib.assertMsg (listed
    == [
      {
        inherit (source "password") recipientMachines;
        file = (source "password").sopsFile;
      }
    ]) "An application must list its gateways' secret files with their machines of other projects."
  && lib.assertMsg (lib.attrNames app.trunks
    == ["carrier" "provider"]
    && app.trunks.carrier.sources == ["192.0.2.1"]
    && app.trunks.provider.sources == "auto")
  "An outbound trunk uses automatic sources by default. Explicit sources replace them."
  && lib.assertMsg (lib.attrNames app.clients
    == ["office"]
    && app.clients.office.sources == ["192.0.2.0/24"]
    && gateway.idr.network.links.physical.publish.sip-tcp.sources == app.clients.office.sources
    && config.system.services.voice.idr.mesh.peers."444444444444".names == ["carrier.test" "sip.provider.example" "office.test"])
  "Only enabled trunks and client groups contribute routes, names and listener sources."
  && lib.assertMsg (gateway.idr.network.links.physical.publish.sip-media.sources == ["198.51.100.0/24"])
  "The gateway's media sources replace the unrestricted default independently of signaling."
  && lib.assertMsg (acceptsClient {sources = lib.mkMerge [[] top.idr-lib.allNetworks];}
    && acceptsClient {enable = false;}
    && !lib.any acceptsClient [
      {}
      {sources = [];}
      {sources = [(lib.mkIf false "192.0.2.1")];}
    ]) "An enabled SIP client group needs at least one source after evaluation."
  && lib.assertMsg (lib.any (entry: entry.proto == "udp" && entry.port == 506) (top.idr-lib.enabledValues config.system.services.gateway.idr.network.links.physical.routes)) "A gateway must reach a UDP trunk on a port below 1024."
  && lib.assertMsg
  (gateway.idr.mesh.singleton.enable
    && calls.idr.mesh.id == "555555555555"
    && calls.idr.sip.callStore.gatewayAddress == gateway.idr.mesh.singleton.address
    && top.idr-lib.secretSourceOf gateway.idr.mesh.peers."555555555555".psk == top.idr-lib.secretSourceOf calls.idr.mesh.peers."444444444444".psk
    && calls.idr.mesh.peers."444444444444".activeInbound
    == [
      {
        proto = "tcp";
        port = 6381;
      }
    ]
    && !(calls.idr.secrets ? sip-recovery-key))
  "The SIP call store must accept the active gateway on its selected port and receive only the mesh peer key."
