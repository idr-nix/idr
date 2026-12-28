top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.sonarqube;
  inherit (cfg) ingress;
  inherit (config.idr) mesh;
  unit = config.systemd.unitName;
  context = cfg.settings."sonar.web.context" or "";
  gateway = name: config.idr.envoy.gateways.${name};
  browsers = map (name: (gateway name).id) ingress.gateways;
  scanners = lib.attrValues cfg.scanners;
  web = browsers != [];
  scan = scanners != [];
  browserPort = {
    proto = "tcp";
    port = ingress.port;
  };
  scannerPort = {
    proto = "tcp";
    port = cfg.scannerPort;
  };
  # A trusted-header listener must stay private even when another role
  # contributes a broader port range to the same service.
  limitedTo = port: ids: let
    overlaps = lib.any (top.idr-lib.portsOverlap port);
  in
    !overlaps config.idr.network.published
    && !lib.any (link: overlaps (top.idr-lib.enabledValues link.inbound)) (lib.attrValues config.idr.network.links)
    && lib.all (id: lib.elem id ids || !overlaps mesh.peers.${id}.activeInbound) (lib.attrNames mesh.peers);
  sso = ingress.oidc != null;
  cluster = "${mesh.id}-sonarqube";
  host = {
    name = cluster;
    domains = [ingress.domain];
    routes = [
      {
        match.prefix = "/";
        route = {
          inherit cluster;
          timeout = "0s";
        };
      }
    ];
  };
  browser = name: {
    ingress.envoy = {
      meshClusters.${cluster} = {
        peer = mesh.id;
        inherit (ingress) port;
      };
      resources.routes = lib.optional (!sso) {
        name = (gateway name).ingress.routes;
        # The server can have switched to OIDC already during a deployment.
        virtual_hosts = [
          (host
            // {
              request_headers_to_remove = map (key: "x-forwarded-${lib.toLower key}") headers;
            })
        ];
      };
    };
  };
  headers = ["Login" "Name" "Email" "Groups"];
  # SonarQube trusts the proxy's headers. Give scanners a separate listener
  # without browser cookies, SSO headers or the monitoring passcode.
  listener = port: ci: {
    listen = "[::]:${toString port}";
    location."/" = {
      proxy_pass = "http://[::1]:${toString cfg.port}";
      proxy_http_version = "1.1";
      proxy_request_buffering = false;
      proxy_buffering = false;
      proxy_set_header =
        {
          host = "Host $http_host";
          passcode = ''X-Sonar-Passcode ""'';
          forwarded =
            if ci
            then "X-Forwarded-For $remote_addr"
            else "X-Forwarded-For $proxy_add_x_forwarded_for";
          proto = "X-Forwarded-Proto ${
            if ci
            then "http"
            else "https"
          }";
        }
        // lib.optionalAttrs (ci || !sso) (lib.genAttrs headers (key: ''X-Forwarded-${key} ""''))
        // lib.optionalAttrs ci {
          cookie = ''Cookie ""'';
          authorization = ''Authorization "Bearer $sonar_token"'';
        };
      "if" =
        if ci
        then {
          "($sonar_token !~ \"^[A-Za-z0-9._~+/-]+=*$\")".return = 401;
        }
        else
          lib.optionalAttrs sso {
            "($http_x_forwarded_login = \"\")".return = 403;
          };
    };
    location."= ${context}/api/monitoring/metrics".return = 404;
  };
in {
  _class = "service";
  key = toString ./auth.nix;
  imports = [
    top.self.modules.service.envoy-gateways
    (lib.modules.importApply ./oidc.nix {inherit top host;})
  ];

  options.idr.sonarqube = {
    ingress = {
      gateways = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = [];
        description = "Envoy gateway entries that serve the browser UI over HTTPS.";
      };
      domain = mkOption {
        type = types.nullOr (types.strMatching "[a-zA-Z0-9.-]+");
        default = null;
        description = "Public DNS name of the browser UI.";
      };
      port = mkOption {
        type = types.port;
        default = 9010;
        description = "Private browser port reachable by the named ingress gateways.";
      };
    };
    scannerPort = mkOption {
      type = types.port;
      default = 9011;
      description = "Port for token access from the declared scanner mesh peers.";
    };
    scanners = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: let
        scanner = cfg.scanners.${name};
      in {
        options = {
          meshId = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            description = "Mesh ID of the runner that submits analyses.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "Mesh peer key shared with the runner.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Runner module supplying the peer grant and idr.sonarqube-scanner.<name>.url. Provide a SonarQube token to each job separately.";
          };
        };
        config.module = {config, ...}: {
          _class = "service";
          key = "${toString ./auth.nix}#${mesh.id}#${name}";
          imports = [mesh.peers.${scanner.meshId}.module];
          options.idr.sonarqube-scanner.${name}.url = mkOption {
            type = types.str;
            readOnly = true;
            default = "http://${mesh.id}.mesh:${toString cfg.scannerPort}${context}";
            defaultText = lib.literalMD "The scanner listener and web context of this SonarQube server.";
            description = "SONAR_HOST_URL for CI jobs.";
          };
          config.assertions = [
            {
              assertion = config.idr.mesh.enable && config.idr.mesh.id == scanner.meshId;
              message = "Use scanner ${name}'s mesh ID for the runner.";
            }
          ];
        };
      }));
      default = {};
      description = "Runner mesh grants for SonarScanner. The scanner uses its own project token.";
    };
  };

  config = lib.mkIf (web || scan || sso) {
    assertions = [
      {
        assertion = mesh.enable && (!web || ingress.domain != null) && (!sso || web);
        message = "SonarQube ${unit} needs an enabled mesh for scanners or ingress. Set ingress.domain for the gateways and select a gateway for OIDC.";
      }
      {
        assertion =
          lib.allUnique ([cfg.port] ++ lib.optional web ingress.port ++ lib.optional scan cfg.scannerPort)
          && (!web || limitedTo browserPort browsers)
          && (!scan || limitedTo scannerPort (map (s: s.meshId) scanners))
          && lib.all (s: !lib.elem s.meshId browsers) scanners;
        message = "Use distinct ports for SonarQube ${unit}, its browser gateways and its scanners. Allow each listener only to its designated peers.";
      }
      {
        assertion = lib.all (key: (cfg.settings."sonar.web.sso.${lib.toLower key}Header" or "X-Forwarded-${key}") == "X-Forwarded-${key}") headers;
        message = "Use SonarQube's standard SSO headers with the managed proxies on ${unit}.";
      }
    ];
    idr.secrets-used = map (s: s.psk) scanners;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (
      (map (id: {${id}.inbound.sonarqube = browserPort;}) browsers)
      ++ (map (s: {
          ${s.meshId} = {
            inherit (s) psk;
            inbound.sonar-scanner = scannerPort;
          };
        })
        scanners)
    ));
    idr.envoy.gateways = lib.genAttrs ingress.gateways browser;

    # Don't expose the server during the initial administrator setup.
    systemd.service.wants = ["${unit}-access.service"];
    services.access = {
      imports = [top.self.modules.service.nginx];
      idr.network.join = unit;
      idr.nginx.settings.http = {
        client_max_body_size = 0;
        # SonarScanner sends a Bearer token to bootstrap the engine, then
        # uses the token as a Basic username. Never forward a password.
        map."$http_authorization $sonar_token" = lib.mkIf scan {
          default = "$remote_user";
          "\"~*^Bearer (.+)$\"" = "$1";
        };
        server =
          lib.optionalAttrs web {browser = listener ingress.port false;}
          // lib.optionalAttrs scan {scanner = listener cfg.scannerPort true;};
      };
      systemd.service = {
        after = ["${unit}.service"];
        bindsTo = ["${unit}.service"];
        partOf = ["${unit}.service"];
      };
    };
  };
}
