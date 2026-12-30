top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  inherit (config.idr) mesh;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  instance = "grafana-renderer-${top.idr-lib.shortHash 12 unit}";
  runtime = "/run/${instance}";
  cfg = config.idr.grafana-image-renderer;
  inherit (cfg) settings port;
  inherit (settings) server;
  tls = server ? certificate-file;
  inherit
    (top.idr-lib.types.jsonMergedBy {
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    })
    json
    ;
  tokens = server.auth-token ++ map (client: client.token) (lib.attrValues cfg.clients);
  credential = secret: "file-${top.idr-lib.shortHash 16 (toString secret.path)}";
  pathFields = {
    server = ["certificate-file" "key-file"];
    tracing = ["client_certificate" "client_key" "trusted_certificate"];
  };
  paths = lib.mapAttrs (section: keys:
    lib.filterAttrs (key: value: lib.elem key keys && isSecret value) (settings.${section} or {}))
  pathFields;
  files = lib.unique (lib.concatMap lib.attrValues (lib.attrValues paths));
  withPaths = lib.mapAttrs (section: values:
    (settings.${section} or {}) // lib.mapAttrs (_: value: "/run/credentials/${unit}.service/${credential value}") values)
  paths;
  prepared =
    settings
    // withPaths
    // {
      server =
        withPaths.server
        // {
          addr = ":${toString port}";
          auth-token = lib.concatMap top.idr-lib.passwordOverlap tokens;
        };
      api =
        (settings.api or {})
        // {
          # The renderer logs the full request URI, including Grafana's render key.
          silence-request-log-path = lib.unique (["/render" "/render/csv" "/metrics" "/healthz" "/render/version"] ++ (settings.api.silence-request-log-path or []));
        };
    };
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings = prepared;
  };
  program = lib.getExe cfg.package;
  # Both tracing and browser headers use the form name=value.
  sample = pkgs.writers.writeJSON "grafana-renderer-example.json" (top.idr-lib.mapSettingsSecrets (_: "name=secret") prepared);
  checked = pkgs.runCommand "grafana-renderer-config" {} ''
    ln -s ${sample} config.json
    ${program} print-config >/dev/null
    touch "$out"
  '';
  # Empty values restore upstream's public default "-". Commas split tokens.
  checkTokens = pkgs.writers.writeNu "check-renderer-tokens" ''
    let tokens = (open config.json).server.auth-token
    if ($tokens | is-empty) or ($tokens | any {|t| $t == "-" or $t != ($t | str trim) or $t =~ '[,[:cntrl:]]' or ($t | is-empty) }) {
      error make --unspanned {msg: "Use nonempty renderer tokens without commas, control characters or surrounding whitespace. The default '-' token is public."}
    }
  '';
  # SIGTERM cancels request contexts. This gauge covers both rendering
  # handlers until they finish writing the response, excluding the scrape.
  waitForRenders = pkgs.writers.writeNu "wait-for-renders" ''
    let url = open --raw /run/credentials/${unit}.service/renderer-metrics
    loop {
      let requests = http get --raw --insecure --redirect-mode error --max-time 3sec $url
      | lines
      | parse 'http_requests_in_flight {count}'
      | get count
      match $requests {
        ["0"] => { break }
        [$n] if $n =~ '^[1-9][0-9]*$' => { sleep 1sec }
        _ => { error make --unspanned {msg: "Missing or invalid renderer http_requests_in_flight metric."} }
      }
    }
  '';
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ../mesh/service-module.nix top)
    (lib.modules.importApply ./clients.nix top)
    (lib.modules.importApply ./telemetry.nix {inherit tls;})
  ];

  options.idr.grafana-image-renderer = {
    package = mkOption {
      type = types.package;
      default = pkgs.grafana-image-renderer;
      defaultText = lib.literalExpression "pkgs.grafana-image-renderer";
      description = "Grafana Image Renderer service package.";
    };
    port = mkOption {
      # Ambient bind privileges would also reach browser processes.
      type = types.ints.between 1024 65535;
      default = 8081;
      description = "Unprivileged HTTP port of the rendering API in the private namespace.";
    };
    settings = mkOption {
      type = types.submodule {
        freeformType = types.lazyAttrsOf json;
        options.server = mkOption {
          type = types.submodule {
            freeformType = types.lazyAttrsOf json;
            options.auth-token = mkOption {
              type = types.listOf top.idr-lib.types.secret;
              default = [];
              description = "Additional accepted tokens, each supplied as a runtime secret. Rotating generated passwords also admit the prepared and previous values.";
            };
          };
          default = {};
          description = "Server settings. IDR sets addr from the port and includes every client's token.";
        };
      };
      default = {};
      description = "Native renderer config.json settings. Secret references supply runtime values or credential paths in certificate and key file settings.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Use a mesh ID or a private namespace for Grafana Image Renderer ${unit}.";
      }
      {
        assertion = tokens != [] && !(server ? addr);
        message = "Give renderer ${unit} clients or settings.server.auth-token, and use port for the listener.";
      }
      {
        assertion = tls == (server ? key-file) && (!tls || isSecret server.key-file);
        message = "Give renderer ${unit} both a certificate-file and a secret key-file to use HTTPS.";
      }
      {
        assertion =
          settings.browser.sandbox
          == true
          && !(settings.browser.namespaced or false)
          && lib.all (flag: !lib.hasInfix flag (settings.browser.flag or "")) ["--no-sandbox" "--disable-seccomp-filter-sandbox" "--disable-namespace-sandbox"];
        message = "Renderer ${unit} uses Chromium's sandbox. Its separate privileged browser.namespaced mode cannot run as this service user.";
      }
    ];

    idr.grafana-image-renderer.settings.browser = {
      path = lib.mkDefault (lib.getExe pkgs.chromium);
      sandbox = lib.mkDefault true;
    };
    idr.secrets-used = rendered.secrets ++ files;
    idr.secrets-restarts = lib.unique (rendered.restartTargets ++ map (s: s.restartTarget) files);
    idr.mesh.healthChecks.renderer = lib.mkIf mesh.enable (
      if tls
      then {tcp = {inherit port;};}
      else {
        http = {
          inherit port;
          path = "/healthz";
        };
      }
    );
    idr.mesh.rolling.restartCheck = lib.mkIf (mesh.enable && mesh.rolling.enable) (lib.mkDefault [
      (lib.getExe' pkgs.util-linux "nsenter")
      "--net=/run/idr-mesh-netns/${unit}/namespace"
      "--"
      "${waitForRenders}"
    ]);

    # Chromium creates these namespaces inside its unprivileged sandbox.
    idr.network.confine = false;
    process.argv = [program "server"];
    systemd.service = {
      description = "Grafana Image Renderer ${unit}";
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) checked;
      environment = {
        HOME = runtime;
        XDG_RUNTIME_DIR = runtime;
        FONTCONFIG_FILE = pkgs.makeFontsConf {fontDirectories = [pkgs.noto-fonts pkgs.noto-fonts-color-emoji];};
      };
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        WorkingDirectory = runtime;
        # The running instance can still have the old port or TLS setting.
        SetCredential = lib.mkIf (mesh.enable && mesh.rolling.enable) [
          "renderer-metrics:http${lib.optionalString tls "s"}://127.0.0.1:${toString port}/metrics"
        ];
        LoadCredential = rendered.credentials ++ map (s: "${credential s}:${s.path}") files;
        UnsetEnvironment = ["AUTH_TOKEN" "BROWSER_SANDBOX" "BROWSER_FLAG" "BROWSER_FLAGS" "BROWSER_NAMESPACED" "SERVER_ADDR"];
        ExecStartPre = [(rendered.render "${runtime}/config.json") checkTokens];
        Restart = "always";
        RestartSec = 5;
        KillMode = "mixed";
        MemoryDenyWriteExecute = false;
        PrivateUsers = true;
        RestrictNamespaces = "user pid net";
        SystemCallFilter = config.idr.preset.systemCallFilter ++ ["~@resources" "capset" "chroot" "seccomp"];
      };
    };
  };
}
