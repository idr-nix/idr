# The Envoy gateways a workload connects to and the module each imports.
top: {
  config,
  options,
  systemdPackage,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  mesh = config.idr.mesh;
  meshId = mesh.id;
  idType = types.strMatching "[0-9a-f]{12}";
  inherit (top.idr-lib.types) corazaPolicy;
  coraza = import ./coraza.nix {
    inherit lib;
    inherit (top) idr-lib;
  };
  policyOption = direction:
    mkOption {
      type = types.nullOr corazaPolicy;
      default = null;
      description = "Coraza policy for this service's HTTP traffic at its ${direction}.";
    };
  routePolicies = direction:
    mkOption {
      type = types.attrsOf (types.nullOr corazaPolicy);
      default = {};
      description = ''
        Overrides of this application's Coraza policy by Envoy HTTP route name at its ${direction}.
        An unlisted route inherits the direction's policy. A policy replaces it for
        the selected route, and null turns off this application's inspection there.
      '';
    };
  secretsOption = gateway:
    mkOption {
      type = types.attrsOf top.idr-lib.types.secretSource;
      default = {};
      example = lib.literalExpression ''{openai-key = {sopsFile = ./openai.enc.json; key = "key";};}'';
      description = ''
        Secret sources that the ${gateway}'s machine reads, such as an API key.
        Each becomes a generic secret of the same name in the ${gateway}'s
        `resources.secrets`, which `envoy` refers to by name.
      '';
    };
  # A declaration, or a SOPS file, possibly one that Nix builds.
  sopsFileOf = certificate:
    if certificate ? sopsFile
    then certificate.sopsFile
    else certificate;

  directionOptions = direction: {
    coraza = policyOption direction;
    corazaRoutes = routePolicies direction;
    secrets = secretsOption direction;
  };
  ingressOptions =
    directionOptions "ingress"
    // {
      certificates = mkOption {
        type = top.idr-lib.types.certificates;
        default = {};
        example = lib.literalExpression ''[top.config.idr.certs."tls-<role id>"]'';
        description = ''
          Certificates for this service's domains, chosen by the role: their
          declarations in `idr.certs`, or their JSON
          SOPS files by name. The ingress's machine reads them, and so do the
          `recipientMachines` of their declarations.
        '';
      };
      tlsListeners = mkOption {
        type = types.listOf types.str;
        default = ["https" "http3"];
        description = ''
          The ingress's TLS listeners that serve this service, which the ingress
          must have. In each, the certificates' domains lead to the filter chains
          of the same names. Plain HTTP reaches this service through the
          ingress's `http` route table.
        '';
      };
      routes = mkOption {
        type = types.str;
        default = "https";
        description = ''
          Which of the ingress's route tables serves this service, chosen by the
          role. The service's `envoy` puts its virtual hosts there.
        '';
      };
      chain = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            serverNames = mkOption {
              type = types.listOf types.nonEmptyStr;
              example = ["builder.example.com"];
              description = "Exact server names of this service's connections.";
            };
            connectionManager = mkOption {
              type = types.attrsOf types.anything;
              default = {};
              example = {
                http2_protocol_options = {
                  initial_stream_window_size = 1048576;
                  initial_connection_window_size = 4194304;
                };
              };
              description = "Fields of Envoy's HTTP connection manager, merged over those of the chain that this one copies.";
            };
          };
        });
        default = null;
        description = ''
          A filter chain of this service's own on each TCP listener of
          `tlsListeners`. A copy of the chain that the listener picks for
          `serverNames`, named `<mesh id>-<listener>`, with
          `connectionManager` in its HTTP connection manager. Settings of a
          connection, such as HTTP/2 flow control windows, then change for
          this service alone.
        '';
      };
      envoy = mkOption {
        type = types.deferredModule;
        default = {};
        description = ''
          Envoy configuration for the ingress, in the format of its `idr.envoy`,
          typically a virtual host in the `routes` table and a cluster. It refers
          to `secrets` by name, and cannot contain secret references: they are
          paths on this service's machine.
        '';
      };
    };
  ingressConfig = import ./ingress.nix {inherit top lib meshId coraza sopsFileOf;};
  exposure = import ./exposure.nix {
    inherit lib;
    service = config;
    pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  };
  egressFor = import ./egress.nix {
    inherit top lib mesh exposure;
    network = config.idr.network;
  };
  grants = lib.concatMap (g:
    lib.optionals (g.egress != null) (map (proxy: {
      inherit (g) id;
      inherit proxy;
    }) ([g.egress.forwardProxy] ++ lib.attrValues g.egress.forwardProxies))) (lib.attrValues gateways);

  connection = name: {
    id,
    psk,
    ingress,
    egress,
    ...
  }: let
    path = "idr.envoy.gateways.${name}";
    outbound = egressFor "${path}.egress" id egress;
    assertions =
      [
        {
          assertion = ingress != null || egress != null;
          message = "${path} needs an ingress or egress block.";
        }
        {
          assertion = lib.length declarationsById.${id} == 1;
          message = "${path}.id must select a distinct mesh ID. Configure both directions for ${toString id} in one named gateway entry.";
        }
      ]
      ++ lib.optionals (egress != null) outbound.assertions;
    secretSets = lib.optional (egress != null) egress.secrets ++ lib.optional (ingress != null) ingress.secrets;
    # The forward proxy grants' passwords, which the gateway reads too.
    passwords = lib.optionals (egress != null) (lib.concatMap (proxy: proxy.passwords) ([egress.forwardProxy] ++ lib.attrValues egress.forwardProxies));
  in {
    inherit id assertions;
    peer = {inherit psk;} // lib.optionalAttrs (egress != null) outbound.peer;
    recipients =
      top.idr-lib.secretSopsFiles (lib.concatMap lib.attrValues secretSets ++ passwords)
      ++ lib.optionals (ingress != null) (lib.mapAttrsToList (_: certificate: {
          file = sopsFileOf certificate;
          recipientMachines = certificate.recipientMachines or [];
        })
        ingress.certificates);

    module = gateway @ {
      config,
      options,
      ...
    }: let
      target = config.idr.mesh;
      selected = mesh.enable && target.enable && target.id == id && mesh.ipv6Prefix != null && target.ipv6Prefix == mesh.ipv6Prefix;
      genericSecrets = secrets: {
        idr.secrets = secrets;
        idr.envoy = _: {
          resources.secrets =
            lib.mapAttrsToList (name: _: {
              inherit name;
              generic_secret.secret = config.idr.secrets.${name};
            })
            secrets;
        };
      };
    in {
      imports = [top.self.modules.service.envoy];
      config = lib.mkMerge [
        {
          assertions =
            assertions
            ++ [
              {
                assertion = selected;
                message =
                  if !mesh.enable || !target.enable
                  then "${path}.module needs idr.mesh.id and idr.mesh.enable = true on both the workload and its gateway."
                  else "The gateway with mesh ID ${toString target.id} in mesh ${toString target.ipv6Prefix} imports the ${path}.module of service ${meshId}, whose ${path}.id is ${toString id} in mesh ${toString mesh.ipv6Prefix}.";
              }
            ];
        }
        (lib.mkIf selected (lib.mkMerge (
          [{idr.mesh.peers.${meshId}.psk = psk;}]
          ++ map genericSecrets secretSets
          ++ lib.optional (ingress != null) (ingressConfig ingress gateway)
          ++ lib.optional (egress != null) (outbound.gatewayConfig gateway)
        )))
      ];
    };
  };

  gateways = config.idr.envoy.gateways;
  declarationsById = builtins.groupBy (gateway: gateway.id) (lib.attrValues gateways);
  connections = lib.mapAttrsToList connection gateways;
in {
  _class = "service";
  key = toString ./gateways.nix;
  imports = [(lib.modules.importApply ../mesh/service-module.nix top)];

  options.idr.envoy.gateways = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: let
      gateway = config;
    in {
      options = {
        id = mkOption {
          type = idType;
          description = "Mesh ID of this Envoy gateway.";
        };
        psk = mkOption {
          type = top.idr-lib.types.secretSource;
          description = "Source of the mesh PSK shared by the workload and this gateway. Both machines read it.";
        };
        ingress = mkOption {
          type = types.nullOr (types.submodule {options = ingressOptions;});
          default = null;
          description = "Ingress settings this workload contributes to the gateway.";
        };
        egress = mkOption {
          type = types.nullOr (types.submodule ({config, ...}: let
            settings = egressFor "idr.envoy.gateways.${name}.egress" gateway.id config;
          in {
            options = directionOptions "egress" // settings.options;
            inherit (settings) config;
          }));
          default = null;
          description = "Egress settings this workload contributes to the gateway.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Module the selected Envoy service imports to serve this workload over the mesh.";
        };
      };
      config.module = (connection name gateway).module;
    }));
    default = {};
    description = "Envoy gateways used by this workload, by local name. Each gateway serves ingress, egress, or both over one mesh peer.";
  };
  config = lib.mkMerge [
    (exposure.config grants)
    {
      assertions =
        [
          {
            assertion = gateways == {} || options.idr.mesh.id.isDefined;
            message = "Set idr.mesh.id on the workload that declares idr.envoy.gateways.";
          }
        ]
        ++ lib.concatMap (gateway: gateway.assertions) connections;
      idr.mesh.peers = lib.mkMerge (map (gateway: {${gateway.id} = gateway.peer;}) connections);
      idr.secrets-recipients = lib.concatMap (gateway: gateway.recipients) connections;
    }
  ];
}
