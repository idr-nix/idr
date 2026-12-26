# One workload uses two independent Envoys, each serving both directions.
{
  lib,
  top,
  meshMachine,
  meshMachineWithPrefix,
  forwardGatewayFor,
  failed,
}: let
  ids = {
    public = "aaaaaaaaaaaa";
    partner = "bbbbbbbbbbbb";
  };
  appId = "cccccccccccc";
  declaration = name: {
    ingress.envoy.resources.routes = [
      {
        name = "dashboard";
        virtual_hosts = [
          {
            inherit name;
            domains = ["${name}.example.test"];
            routes = [
              {
                match.prefix = "/";
                direct_response.status = 200;
              }
            ];
          }
        ];
      }
    ];
    egress = {
      domains = ["api.${name}.example.test"];
      listeners = [];
      secrets.token.exec = "printf %s ${name}-token";
      forwardProxies.api = {
        hostnames = ["api.${name}.example.test"];
        tls = name == "partner";
      };
    };
  };
  workerModule = {
    imports = [top.self.modules.service.envoy-gateways];
    idr.envoy.gateways = lib.genAttrs ["public" "partner"] declaration;
  };
  # The deployment role binds the workload's local names to actual peers.
  workload = extra:
    (meshMachine {
      app = {
        imports = [workerModule extra];
        idr.mesh.id = appId;
        idr.envoy.gateways =
          lib.mapAttrs (name: id: {
            inherit id;
            psk.exec = "printf %s ${name}-psk";
          })
          ids;
      };
    }).system.services.app;
  app = workload {process.argv = ["worker"];};
  gateways = app.idr.envoy.gateways;
  gatewayFor = id: module:
    forwardGatewayFor {
      inherit id;
      clients = [module];
    };
  works = name: id: let
    link = gateways.${name};
    gateway = gatewayFor id link.module;
    clientPeer = app.idr.mesh.peers.${id};
    serverPeer = gateway.idr.mesh.peers.${appId};
    domain = "api.${name}.example.test";
    table = lib.findFirst (table: table.name == "dashboard") {} gateway.idr.envoy.resources.routes;
    grant = gateway.idr.forwardProxy.clients.${appId}."3128";
  in
    failed gateway
    == []
    && clientPeer.psk.source.exec == link.psk.exec
    && serverPeer.psk.source.exec == link.psk.exec
    && clientPeer.names == [domain]
    && clientPeer.trust == lib.optional (name == "partner") "ca"
    && serverPeer.activeInbound
    == [
      {
        proto = "tcp";
        port = 3128;
      }
    ]
    && link.egress.forwardProxies.api.url == "http://${id}.mesh:3128"
    && grant.hostnames == [domain]
    && grant.tls == (name == "partner")
    && gateway.idr.envoy.issued == lib.optional (name == "partner") domain
    && gateway.idr.secrets.token.source.exec == link.egress.secrets.token.exec
    && map (host: host.name) table.virtual_hosts == [name];
  wrongImport = gatewayFor ids.public gateways.partner.module;
  outside = let
    client = {
      imports = [top.self.modules.service.envoy-gateways];
      process.argv = ["worker"];
      idr.envoy.gateways.public = {
        id = ids.public;
        psk.exec = "printf public-psk";
        ingress = {};
      };
    };
  in
    (meshMachine {
      anonymous = client;
      disabled = {
        imports = [client];
        idr.mesh.id = appId;
        idr.mesh.enable = false;
      };
    }).system.services;
  otherMesh =
    (meshMachineWithPrefix "fd00:aaaa:bbbb" {
      proxy = {
        imports = [gateways.partner.module];
        idr.mesh.id = ids.partner;
      };
    }).system.services.proxy;
  duplicate = workload {idr.envoy.gateways.partner.id = lib.mkForce ids.public;};
  noDirection = workload {
    idr.envoy.gateways.unused = {
      id = "dddddddddddd";
      psk.exec = "printf unused";
    };
  };
  rejects = extra: !(builtins.tryEval (builtins.attrNames (workload extra).idr.mesh.peers)).success;
  envoyApp = workload top.self.modules.service.envoy;
  boot = builtins.fromJSON (builtins.unsafeDiscardStringContext envoyApp.configData."envoy.json".source.text);
in
  lib.assertMsg (failed app == [] && lib.attrNames app.idr.mesh.peers == lib.sort lib.lessThan (lib.attrValues ids) && app.process.argv == ["worker"] && !(app.configData ? "envoy.json")) "A workload must use the gateways bound by its role while running its own process."
  && lib.assertMsg (!(boot ? gateways) && lib.attrNames envoyApp.idr.mesh.peers == lib.attrNames app.idr.mesh.peers) "An Envoy workload may itself use gateways and must keep their declarations out of its bootstrap."
  && lib.assertMsg (lib.all lib.id (lib.mapAttrsToList works ids)) "Each gateway must receive only its own routes, secrets and grants, with the corresponding PSK, DNS, trust and proxy URL on the workload."
  && lib.assertMsg (failed outside.disabled == [] && lib.any (lib.hasInfix "idr.mesh.id") (failed outside.anonymous)) "A workload outside the mesh can keep its gateway declarations with its configured mesh ID."
  && lib.assertMsg (lib.all (gateway:
    lib.any (lib.hasInfix "imports the idr.envoy.gateways.partner.module") (failed gateway)
    && gateway.idr.mesh.peers == {}
    && gateway.idr.forwardProxy.clients == {}
    && !(gateway.idr.secrets ? token)
    && gateway.idr.envoy.resources.routes == []
    && gateway.idr.envoy.sources == {}) [wrongImport otherMesh]) "An import on the wrong gateway must fail without contributing peer access, secrets or routes."
  && lib.assertMsg (lib.any (lib.hasInfix "distinct mesh ID") (failed duplicate)) "A workload must use one named entry per Envoy mesh ID."
  && lib.assertMsg (lib.any (lib.hasInfix "needs an ingress or egress block") (failed noDirection)) "Each named gateway must select a direction."
  && lib.assertMsg (lib.all (direction: rejects {idr.${direction}.id = ids.public;}) ["ingress" "egress"]) "Workloads must declare Envoy gateways by name."
  && lib.assertMsg (rejects {idr.envoy.gateways.unbound.ingress.coraza = {};}) "The role must bind each named gateway to a mesh ID."
