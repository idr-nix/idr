top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption mkDefault types;
  inherit (top.idr-lib) isSecret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.temporal-ui;
  inherit (cfg) settings ingress;
  inherit (config.idr) mesh;
  unit = config.systemd.unitName;
  runtime = "temporal-ui-${unit}";
  providers = settings.auth.providers or [];
  provider =
    if settings.auth.enabled && providers != []
    then lib.head providers
    else null;
  callback = builtins.match "(https?)://([^/]+)/.*" (provider.callbackUrl or "");
  tls = settings.uiServerTLS or {};
  https = (tls.certFile or "") != "";
  cluster = "temporal-ui-${mesh.id}";
  gateway = name: config.idr.envoy.gateways.${name};
  prefix = lib.removeSuffix "/" (settings.publicPath or "");
  inherit
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    })
    json
    ;
  check = {
    inherit (settings) port;
    host =
      if lib.elem settings.host ["[::]" ""]
      then "::1"
      else if settings.host == "0.0.0.0"
      then "127.0.0.1"
      else lib.removePrefix "[" (lib.removeSuffix "]" settings.host);
  };

  # Only the gRPC client and the mutual TLS listener use CertLoader. They
  # watch the certificate file on new handshakes, so give them the live pair.
  paths = lib.filter (path: isSecret (lib.attrByPath path null settings)) [
    ["tls" "caFile"]
    ["tls" "certFile"]
    ["tls" "keyFile"]
    ["uiServerTLS" "certFile"]
    ["uiServerTLS" "keyFile"]
    ["uiServerTLS" "mTLS" "caFile"]
  ];
  live = path: lib.last path != "caFile" && (lib.head path == "tls" || tls ? mTLS);
  files = select: lib.unique (map (path: lib.getAttrFromPath path settings) (lib.filter select paths));
  watched = files live;
  targets = map (secret: secret.reloadTarget) watched;
  fixed = files (path: !live path);
  file = secret: "file-${top.idr-lib.shortHash 16 (toString secret.path)}";
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = runtime;
    settings = lib.updateManyAttrsByPath (map (path: {
        inherit path;
        update = secret:
          if live path
          then secret.path
          else "/run/credentials/${unit}.service/${file secret}";
      })
      paths)
    settings;
  };
in {
  _class = "service";
  key = toString ./ui.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.envoy-gateways
    top.self.modules.service.telemetry
    (top.idr-lib.blockSecretRotation "Temporal UI on ${unit} needs a matching OIDC registration. Register a second client before switching the UI." [
      (provider.clientSecret or null)
    ])
  ];

  options.idr.temporal-ui = {
    package = mkOption {
      type = types.package;
      default = pkgs.temporal-ui-server;
      defaultText = lib.literalExpression "pkgs.temporal-ui-server";
      description = "Temporal UI server with its bundled web application.";
    };
    settings = mkOption {
      type = types.lazyAttrsOf json;
      default = {};
      apply = raw:
        raw
        // {
          host = top.idr-lib.normalizeHost raw.host;
          auth = {enabled = (raw.auth.providers or []) != [];} // (raw.auth or {});
        };
      description = ''
        Native Temporal UI YAML settings. Set `temporalGrpcAddress` to the
        frontend. The UI listens on `[::]:8080`. Configuring a provider
        enables OIDC by default. Secrets in TLS file settings supply
        credential paths. Other secrets supply their values.
      '';
    };
    ingress.gateways = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = "Envoy gateways that serve this UI over HTTPS.";
    };
    ingress.domain = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default =
        if callback != null && lib.head callback == "https"
        then lib.last callback
        else null;
      defaultText = lib.literalMD "The authority in the OIDC provider's HTTPS callback URL, or null.";
      description = "Public UI domain for these gateways, including a nonstandard port.";
    };
    autheliaClient = mkOption {
      type = types.nullOr types.attrs;
      readOnly = true;
      default =
        if provider != null
        then {
          client_id = provider.clientId;
          redirect_uris = [provider.callbackUrl];
          scopes = provider.scopes;
          token_endpoint_auth_method = "client_secret_basic";
        }
        else null;
      defaultText = lib.literalMD "The registration for the first enabled OIDC provider, or null.";
      description = "Authelia client attributes. Supply the secret digest, claims and authorization policy at the issuer.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give Temporal UI ${unit} a private namespace with idr.mesh.id or idr.network.join.";
      }
      {
        assertion = (settings.temporalGrpcAddress or "") != "" && (types.ints.between 1 65535).check settings.port;
        message = "Set idr.temporal-ui.settings.temporalGrpcAddress and a valid TCP port on ${unit}.";
      }
      {
        assertion =
          !settings.auth.enabled
          || (provider
            != null
            && (provider.providerUrl or "") != ""
            && (provider.clientId or "") != ""
            && callback != null
            && lib.elem "openid" (provider.scopes or []));
        message = "Enable OIDC on ${unit} with auth.providers containing providerUrl, clientId, callbackUrl and scopes including openid.";
      }
      {
        assertion = lib.all (p: !(p ? clientSecret) || isSecret p.clientSecret) providers && (!(settings.tls ? keyData) || isSecret settings.tls.keyData);
        message = "Use secret references for Temporal UI ${unit} OIDC clientSecret and TLS keyData.";
      }
      {
        assertion = https == ((tls.keyFile or "") != "") && (!(tls ? mTLS) || (https && (tls.mTLS.caFile or "") != ""));
        message = "Temporal UI ${unit} needs both uiServerTLS.certFile and keyFile for HTTPS, and mTLS.caFile for mutual TLS.";
      }
      {
        assertion = ingress.gateways == [] || (mesh.enable && ingress.domain != null && !https);
        message = "Use an enabled mesh, ingress.domain and HTTP inside the mesh for Temporal UI ${unit} with an Envoy ingress.";
      }
    ];
    idr.temporal-ui.settings = {
      enableUi = mkDefault true;
      port = mkDefault 8080;
      host = mkDefault "[::]";
      disableNewsFetch = mkDefault true;
      # The upstream HTTP request logger includes the OIDC callback query.
      hideLogs = mkDefault true;
      tls.enableHostVerification = mkDefault true;
    };

    idr.secrets-used = rendered.secrets ++ fixed ++ watched;
    idr.secrets-restarts = lib.unique (rendered.restartTargets ++ map (secret: secret.restartTarget) fixed);
    idr.mesh = lib.mkIf mesh.enable {
      rolling.enable = mkDefault (!mesh.singleton.enable);
      healthChecks.ready =
        if https
        then {tcp = check;}
        else {http = check // {path = "/healthz";};};
      peers = lib.mkMerge (map (name: {
          ${(gateway name).id}.inbound.temporal-ui = {
            proto = "tcp";
            inherit (settings) port;
          };
        })
        ingress.gateways);
    };
    idr.envoy.gateways = lib.genAttrs ingress.gateways (name: {
      ingress.envoy = {
        meshClusters.${cluster} = {
          peer = mesh.id;
          inherit (settings) port;
        };
        resources.routes = [
          {
            name = (gateway name).ingress.routes;
            virtual_hosts = [
              {
                name = cluster;
                domains = [ingress.domain];
                routes = [
                  {
                    match.path = "${prefix}/healthz";
                    direct_response.status = 404;
                  }
                  {
                    match.prefix = "${prefix}/";
                    route = {
                      inherit cluster;
                      timeout = "0s";
                    };
                  }
                ];
              }
            ];
          }
        ];
      };
    });

    process.argv = [(lib.getExe cfg.package) "--root" "/run/${runtime}" "--config" "." "start"];
    systemd.service = {
      description = "Temporal UI ${unit}";
      wants = targets;
      after = targets;
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        LoadCredential = rendered.credentials ++ map (secret: "${file secret}:${secret.path}") fixed;
        SupplementaryGroups = lib.unique (map (secret: secret.group) watched);
        ExecStartPre = rendered.render "/run/${runtime}/base.yaml";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK"];
        AmbientCapabilities = lib.optional (settings.port < 1024) "CAP_NET_BIND_SERVICE";
        RestartSec = "5s";
      };
    };
  };
}
