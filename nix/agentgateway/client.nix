# For a service that uses an agentgateway of its mesh: what it adds to that
# gateway, and the module that the gateway imports for it.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  cfg = config.idr.agentgateway;
  meshId = config.idr.mesh.id;
  meshPrefix = toString config.idr.mesh.ipv6Prefix;

  format = import ./options.nix {
    inherit lib;
    inherit (top) idr-lib;
  } ["idr" "agentgateway"];
  coraza = import ../coraza/policy.nix {inherit lib;};
  overrides = types.attrsOf (types.nullOr coraza.type);
  hasCoraza = cfg.coraza != null || cfg.corazaRoutes != {} || cfg.corazaEndpoints != {};
  unknownEndpoints = lib.subtractLists ["llm" "mcp"] (lib.attrNames cfg.corazaEndpoints);

  # agentgateway's own configuration: what is not idr's.
  native = builtins.removeAttrs cfg ["id" "psk" "names" "tls" "recipientMachines" "module" "coraza" "corazaRoutes" "corazaEndpoints"];

  isObject = value: lib.isAttrs value && !(value ? outPath);
  # A secret source in the configuration, as in idr.secrets-source: read
  # from a SOPS file, or generated from inputs, of which it may have none.
  # Only a source has these fields with such values: agentgateway's own
  # fields have other names, and the maps that it takes hold text.
  # `asPath = true` asks for its file's path wherever it is, as of a
  # reference.
  fields = ["key" "sopsFile" "format" "path" "restartUnits" "reloadUnits" "exec" "template" "secrets" "asPath"];
  isFile = value: lib.isPath value || value ? outPath || (lib.isString value && lib.hasPrefix "/" value);
  isSource = value:
    isObject value
    && !(isSecret value)
    && lib.all (field: lib.elem field fields) (lib.attrNames value)
    && ((value ? sopsFile && isFile value.sopsFile) || ((value ? exec || value ? template) && lib.isAttrs (value.secrets or null)));
  # The sources with where they are: a list's element by its `id`, which
  # tells it, or else by its position.
  step = position: element:
    if lib.isString (element.id or null)
    then "id:${element.id}"
    else "#${toString position}";
  # What is meant as a source and is none, and would reach the gateway as
  # configuration. A map of one text, as of a header named `template`, may
  # well be configuration.
  almost = value:
    if isObject value && !(isSecret value)
    then
      lib.optional (!(isSource value) && lib.all (field: lib.elem field fields) (lib.attrNames value) && (value ? sopsFile || (lib.length (lib.attrNames value) > 1 && (value ? exec || value ? template)))) value
      ++ lib.optionals (!(isSource value)) (lib.concatMap almost (lib.attrValues value))
    else if lib.isList value
    then lib.concatMap almost value
    else [];
  collect = path: value:
    if isSource value
    then [
      {
        inherit path;
        source = value;
      }
    ]
    else if isObject value
    then lib.concatLists (lib.mapAttrsToList (field: collect (path ++ [field])) value)
    else if lib.isList value
    then lib.concatLists (lib.imap0 (position: element: collect (path ++ [(step position element)]) element) value)
    else [];
  sources = collect [] native;
  # The gateway's machine reads a source under this name, which tells this
  # service and the source's place, and so stays when the secret changes.
  named = path: "agentgateway-${meshId}-${builtins.substring 0 16 (builtins.hashString "sha256" (builtins.toJSON path))}";
  # Secret references, also among a generated source's inputs: they are paths
  # on this service's machine.
  references = value:
    if isSecret value || (isObject value && isSecret (builtins.removeAttrs value ["asPath"]))
    then [value]
    else if isObject value
    then lib.concatMap references (lib.attrValues value)
    else if lib.isList value
    then lib.concatMap references value
    else [];
  # The configuration with the gateway's reference in each source's place.
  replace = secrets: path: value:
    if isSource value
    then secrets.${named path} // lib.optionalAttrs ((value.asPath or null) == true) {asPath = true;}
    else if isObject value
    then lib.mapAttrs (field: replace secrets (path ++ [field])) value
    else if lib.isList value
    then lib.imap0 (position: element: replace secrets (path ++ [(step position element)]) element) value
    else value;

  # The SOPS files of sources, also nested ones, with the machines of other
  # projects that read them. A source read from SOPS has no inputs.
  sopsFiles = added: found:
    lib.concatMap (source:
      if (source.sopsFile or null) != null
      then [
        {
          file = source.sopsFile;
          recipientMachines = (source.recipientMachines or []) ++ added;
        }
      ]
      else sopsFiles added (lib.filter isObject (lib.attrValues (source.secrets or {}))))
    found;

  # What this service's own evaluation refuses, and the gateway's too: the
  # two may be on different machines.
  refused = [
    {
      assertion = !hasCoraza || cfg.id != null;
      message = "Service ${toString meshId} needs idr.agentgateway.id to use coraza, corazaRoutes or corazaEndpoints.";
    }
    {
      assertion = unknownEndpoints == [];
      message = "idr.agentgateway.corazaEndpoints entries ${lib.concatStringsSep ", " unknownEndpoints} for service ${toString meshId} must be llm or mcp.";
    }
    {
      assertion = lib.all (name: lib.elem name cfg.names) cfg.tls;
      message = "idr.agentgateway.tls of service ${toString meshId} may list only names of idr.agentgateway.names.";
    }
    {
      assertion = references native == [];
      message = "idr.agentgateway of service ${toString meshId} holds secret references, which are paths on its own machine; give secret sources, which the gateway's machine reads.";
    }
    {
      assertion = lib.all (entry: (entry.source.sopsFile or null) == null || entry.source ? key) sources;
      message = "idr.agentgateway of service ${toString meshId}: a secret source read from SOPS needs its key.";
    }
    {
      assertion = almost native == [];
      message = "idr.agentgateway of service ${toString meshId} holds what looks like a secret source and is none: give `sopsFile` as a path, and `exec` or `template` with `secrets`, which may be empty.";
    }
    {
      # Two elements of a list with the same `id`, where they do not merge.
      assertion = lib.allUnique (map (entry: entry.path) sources);
      message = "idr.agentgateway of service ${toString meshId}: secret sources in list elements with the same id cannot be told apart.";
    }
  ];

  # Whether a gateway is the one this service chose, in its mesh, which both
  # must have. A gateway gets this service's configuration, secrets and PSK
  # only then.
  chosen = gateway: gateway.idr.mesh.id == cfg.id && gateway.idr.mesh.ipv6Prefix != null && toString gateway.idr.mesh.ipv6Prefix == meshPrefix;

  # The ports of routes, LLM and MCP that clients reach at this gateway.
  listeners = import ./listeners.nix {inherit lib;};
in {
  _class = "service";
  key = toString ./client.nix;
  imports = [top.self.modules.service.mesh];

  options.idr.agentgateway = mkOption {
    description = ''
      What this service adds to the agentgateway that it uses, in
      agentgateway's own format, as in the gateway's
      `idr.agentgateway-server`: typically a model or an MCP target. Where
      the gateway takes a secret reference, give a secret source: `sopsFile`
      with `key`, or `exec` or `template` with `secrets`, which may be
      empty. The gateway's machine reads it.
    '';
    default = {};
    type = types.submodule {
      freeformType = types.attrsOf format.json;
      options = {
        coraza = mkOption {
          type = types.nullOr coraza.type;
          default = null;
          description = "Default Coraza policy for this application's calls to HTTP routes, LLM and MCP endpoints at its agentgateway. The gateway identifies its caller by the connecting mesh address.";
        };
        corazaRoutes = mkOption {
          type = overrides;
          default = {};
          description = "Caller policy by named top-level HTTP route on the selected agentgateway. An omitted name inherits coraza. A policy replaces that default and null turns off the caller policy on this route. A gateway-owned route policy still applies.";
        };
        corazaEndpoints = mkOption {
          type = overrides;
          default = {};
          description = "Caller policy for the selected agentgateway's llm or mcp section. An omitted endpoint inherits coraza. A policy replaces that default and null turns off the caller policy at the endpoint.";
        };
        id = mkOption {
          type = types.nullOr (types.strMatching "[0-9a-f]{12}");
          default = null;
          example = "b2b2b2b2b2b2";
          description = "Mesh ID of the agentgateway that this service uses, if any.";
        };
        psk = mkOption {
          type = top.idr-lib.types.secretSource;
          description = ''
            Secret source of the PSK that this service and the gateway share.
            The gateway's machine reads it too, so it cannot be a reference.
          '';
        };
        names = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["api.openai.com"];
          description = "Domains that this service resolves to the gateway, as in the mesh's peer `names`.";
        };
        tls = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["api.openai.com"];
          description = ''
            Of `names`, those that this service calls over HTTPS. The gateway
            has the certificate `agentgateway` for them, from its own
            authority, which this service trusts. The gateway's role sets
            `idr.mesh.tls.caSecret` and a gateway with `tls` that names the
            certificate.
          '';
        };
        recipientMachines = mkOption {
          type = types.listOf types.raw;
          default = [];
          example = lib.literalExpression "[ inputs.gateways.nixosConfigurations.gateway-1 ]";
          description = ''
            Machines of other projects that read the SOPS files of the secret
            sources in this configuration, as a gateway's in another project
            does; they become recipients of them. The PSK's source names its
            own.
          '';
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = ''
            Module for the gateway's service to import: it makes this service
            a peer of the gateway, which it may connect to at the ports of the
            gateways that LLM, MCP and the routes attach to, and adds this
            configuration and its secrets to the gateway's.
          '';
        };
      };
    };
  };

  config = {
    assertions = refused;

    # The gateway reads these files, which only this service's project can
    # give it access to.
    idr.secrets-recipients = lib.optionals (cfg.id != null) (sopsFiles [] [cfg.psk] ++ sopsFiles cfg.recipientMachines (map (entry: entry.source) sources));

    idr.mesh.peers = lib.mkIf (cfg.id != null) {
      ${cfg.id} = {
        inherit (cfg) psk names;
        trust = lib.optional (cfg.tls != []) "ca";
      };
    };

    idr.agentgateway.module = gateway: {
      imports = [top.self.modules.service.agentgateway-server];
      assertions =
        refused
        ++ [
          {
            assertion = chosen gateway.config;
            message = "The agentgateway with mesh ID ${toString gateway.config.idr.mesh.id} in mesh ${toString gateway.config.idr.mesh.ipv6Prefix} imports the idr.agentgateway.module of service ${toString meshId}, whose idr.agentgateway.id is ${toString cfg.id} in mesh ${meshPrefix}.";
          }
        ];
      # This service may connect to the ports that serve requests.
      idr.mesh.peers = lib.mkIf (chosen gateway.config) {
        ${meshId} = {
          inherit (cfg) psk;
          inbound =
            map (port: {
              proto = "tcp";
              inherit port;
            })
            (listeners gateway.config.idr.agentgateway-server).ports;
        };
      };
      idr.secrets-source = lib.mkIf (chosen gateway.config) (lib.listToAttrs (map (entry: lib.nameValuePair (named entry.path) (builtins.removeAttrs entry.source ["asPath"])) sources));
      idr.agentgateway-server = lib.mkIf (chosen gateway.config) (lib.mkMerge [
        (replace gateway.config.idr.secrets [] native)
        {issued = cfg.tls;}
        # Replicas share a mesh identity. Include an opted-out replica so
        # that the gateway can diagnose a disagreement with another one.
        (lib.optionalAttrs (config.idr.mesh.ipv6Prefix != null) {
          coraza.callers.${top.idr-lib.meshRange config.idr.mesh} = {
            default = cfg.coraza;
            routes = cfg.corazaRoutes;
            endpoints = cfg.corazaEndpoints;
          };
        })
      ]);
    };
  };
}
