top: {
  config,
  lib,
  options,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top) idr-lib;
  settings = import ./settings.nix {inherit lib idr-lib;};
  application = config.idr.mesh or {};
  gateways = config.idr.nginx.gateways;
  peers = lib.filter (mesh: mesh != null) (lib.mapAttrsToList (_: gateway: gateway.mesh) gateways);

  # The application project owns the SOPS rules even when only the
  # gateway's machine reads a file, including inputs of generated secrets.
  recipients = secret: let
    source = secret.source or {};
  in
    if (source.sopsFile or null) == null
    then lib.concatMap recipients (lib.attrValues (source.secrets or {}))
    else
      lib.optional (source.recipientMachines != []) {
        file = source.sopsFile;
        inherit (source) recipientMachines;
      };

  # Keep definitions until the receiving service merges them. A reference
  # names a file on the application's machine, so carry only its source.
  transfer = lib.modules.mapDefinitionValue (value:
    if idr-lib.isSecret value
    then
      if value ? source
      then idr-lib.secretSourceOf value
      else throw "A secret in idr.nginx.gateways needs its source so that the gateway's machine can provide it."
    else if lib.isAttrs value && !lib.isDerivation value
    then lib.mapAttrs (_: transfer) value
    else value);

  gatewayModule = name: mesh: definitions: {
    config,
    options,
    ...
  }: let
    target = config.idr.mesh or {};
    resolver = config.idr.network.resolver or null;
    selected =
      mesh
      == null
      || (
        (application.enable or false)
        && (target.enable or false)
        && target.id == mesh.id
        && application.ipv6Prefix != null
        && application.ipv6Prefix == target.ipv6Prefix
      );
    upstream = name: backend: {
      zone = lib.mkDefault "${name} 256k";
      resolver = lib.mkDefault "[${resolver}] ipv4=off valid=2s";
      server.${application.id} = "${application.id}.mesh:${toString backend.port} resolve";
    };
  in {
    imports = [top.self.modules.service.nginx];
    config = lib.mkMerge [
      {
        assertions = lib.optionals (mesh != null) [
          {
            assertion = selected;
            message = "idr.nginx.gateways.${name}.module must be imported by mesh workload ${mesh.id} in the application's cluster.";
          }
          {
            assertion = !selected || mesh.upstreams == {} || resolver != null;
            message = "idr.nginx.gateways.${name}.mesh.upstreams needs a private namespace with an IDR resolver.";
          }
        ];
      }
      (lib.mkIf selected {
        idr.nginx.settings = lib.modules.mkAliasAndWrapDefsWithPriority transfer definitions;
      })
      (lib.optionalAttrs (options ? idr.mesh) (lib.mkIf (selected && mesh != null) {
        idr.mesh.peers.${application.id}.psk = mesh.psk;
        idr.nginx.settings.http.upstream = lib.mkIf (resolver != null && mesh.upstreams != {}) (lib.mapAttrs upstream mesh.upstreams);
      }))
    ];
  };

  meshType = types.submodule {
    options = {
      id = mkOption {
        type = types.strMatching "[0-9a-f]{12}";
        description = "Mesh ID of the Nginx gateway.";
      };
      psk = mkOption {
        type = idr-lib.types.secretSource;
        description = "Source of the mesh preshared key that the application and gateway machines both read.";
      };
      upstreams = mkOption {
        type = types.attrsOf (types.submodule {
          options.port = mkOption {
            type = types.ints.between 1 65535;
            description = "TCP port of the application that Nginx may reach through this upstream.";
          };
        });
        default = {};
        description = "Named HTTP upstreams for the application's ready mesh instances.";
      };
    };
  };
in {
  _class = "service";
  key = toString ./gateways.nix;

  options.idr.nginx.gateways = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      options,
      ...
    }: {
      options = {
        mesh = mkOption {
          type = types.nullOr meshType;
          default = null;
          description = "Peer with a gateway in this application's mesh cluster. Omit for configuration alone.";
        };
        settings = mkOption {
          inherit (settings) type;
          default = {};
          description = "Contribution to the gateway's `idr.nginx.settings`, merged on its machine.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Module the Nginx service imports to serve this application.";
        };
      };
      config.module = gatewayModule name config.mesh options.settings;
    }));
    default = {};
    description = "Nginx gateways that serve this application, by local name.";
  };

  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.secrets-recipients) {
      idr.secrets-recipients = lib.concatMap (gateway:
        lib.concatMap recipients (settings.generate gateway.settings).secrets)
      (lib.attrValues gateways);
    })
    {
      assertions = [
        {
          assertion = peers == [] || (application.enable or false);
          message = "idr.nginx.gateways.<name>.mesh needs a mesh workload with idr.mesh.id.";
        }
      ];
    }
    (lib.optionalAttrs (options ? idr.mesh) {
      idr.mesh.peers = lib.mkMerge (map (mesh: {
          ${mesh.id} = {
            inherit (mesh) psk;
            inbound = top.idr-lib.portRules (lib.mapAttrsToList (_: backend: {
                proto = "tcp";
                inherit (backend) port;
              })
              mesh.upstreams);
          };
        })
        peers);
    })
  ];
}
