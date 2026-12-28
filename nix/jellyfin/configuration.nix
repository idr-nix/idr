top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  inherit (top.idr-lib) isSecret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.jellyfin;
  inherit (cfg) admin runtime;
  inherit (cfg.settings) system network encoding;
  unit = config.systemd.unitName;

  value =
    types.oneOf [
      types.bool
      types.int
      types.float
      types.str
      top.idr-lib.types.settingsSecret
      (types.listOf value)
      (types.attrsOf value)
    ]
    // {description = "native Jellyfin setting or secret";};
  section = file:
    mkOption {
      type = types.attrsOf value;
      default = {};
      description = "Native top-level elements of Jellyfin's ${file}. Elements that are not declared keep their existing value.";
    };

  reserved =
    lib.intersectLists (lib.attrNames system) ["IsStartupWizardCompleted" "PreviousVersion" "PreviousVersionStr" "CachePath"]
    ++ lib.intersectLists (lib.attrNames network) ["InternalHttpPort" "EnableIPv4"];
  sensitive = field: builtins.match ".*(password|passcode|secret|token|apikey)" (lib.toLower field) != null;
  exposed = settings:
    if isSecret settings
    then []
    else if lib.isAttrs settings
    then lib.concatLists (lib.mapAttrsToList (field: inner: lib.optional (sensitive field && inner != "" && !isSecret inner) field ++ exposed inner) settings)
    else if lib.isList settings
    then lib.concatMap exposed settings
    else [];
  invalidNames = lib.filter (name: builtins.match ''[^[:cntrl:]"<>|:*?\/]+'' name == null) (lib.attrNames cfg.libraries);

  # Jellyfin reads the certificate from a file, so a secret one stays a
  # credential and prepare.nu fills in its path.
  certificate = lib.optional (isSecret (network.CertificatePath or null)) network.CertificatePath;
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = runtime.instance;
    settings = {
      settings = {
        system = system // {CachePath = runtime.cache;};
        network = removeAttrs network (lib.optional (certificate != []) "CertificatePath");
        inherit encoding;
      };
      libraries = lib.mapAttrs (_: library: {inherit (library) collectionType paths options;}) cfg.libraries;
      admin = admin.name;
      inherit (cfg) port;
    };
  };
  hook = name: constants: file: "${pkgs.writers.writeNu name (
    lib.concatStrings (lib.mapAttrsToList (constant: text: "const ${constant} = ${builtins.toJSON text}\n") constants)
    + builtins.readFile file
  )}";
in {
  _class = "service";
  imports = [
    (top.idr-lib.blockSecretRotation "Jellyfin ${unit} keeps its administrator's password in its database. Change it there together with the secret." [admin.password])
  ];

  options.idr.jellyfin = {
    admin = {
      name = mkOption {
        type = types.nonEmptyStr;
        description = "Name of the administrator that the first start creates.";
      };
      password = mkOption {
        type = top.idr-lib.types.secret;
        description = "Password of the administrator. On an existing server supply the current password.";
      };
    };
    settings = {
      system = section "system.xml";
      network = section "network.xml";
      encoding = section "encoding.xml";
    };
    libraries = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          collectionType = mkOption {
            type = types.nonEmptyStr;
            example = "movies";
            description = "Jellyfin's native collection type.";
          };
          paths = mkOption {
            type = types.listOf (types.strMatching "/.*");
            default = [];
            example = ["/srv/media"];
            description = "Absolute media directories. Paths added elsewhere remain in the library.";
          };
          options = mkOption {
            type = types.attrsOf value;
            default = {};
            description = "Native LibraryOptions fields.";
          };
        };
      });
      default = {};
      description = "Libraries to add or update at startup, by name. Libraries that are not declared remain.";
    };
  };

  config = {
    assertions = [
      {
        assertion = reserved == [];
        message = "Jellyfin ${unit} manages these settings itself: ${lib.concatStringsSep ", " reserved}.";
      }
      {
        assertion = exposed [cfg.settings (lib.mapAttrsToList (_: library: library.options) cfg.libraries)] == [];
        message = "Use secret references for passwords, passcodes, tokens, API keys and secrets in the settings and library options of Jellyfin ${unit}.";
      }
      {
        # Jellyfin would store such a name differently and add the library
        # again on every start.
        assertion = invalidNames == [];
        message = "Rename these libraries of Jellyfin ${unit}: ${lib.concatMapStringsSep ", " builtins.toJSON invalidNames}. A name must not be empty or contain a control character or any of \" < > | : * ? \\ /.";
      }
      {
        assertion = lib.isString network.BaseUrl && builtins.match "(/[A-Za-z0-9_.~-]+)*" network.BaseUrl != null;
        message = "Set idr.jellyfin.settings.network.BaseUrl on ${unit} to an empty string or a path such as /jellyfin.";
      }
      {
        # Jellyfin falls back to its default ports when both are equal.
        assertion = cfg.port != (network.InternalHttpsPort or 8920);
        message = "Give Jellyfin ${unit} an InternalHttpsPort distinct from its HTTP port.";
      }
      {
        assertion = (network.RequireHttps or false) != true;
        message = "Jellyfin ${unit} is set up over HTTP on its loopback. Require HTTPS at the gateway instead of with RequireHttps.";
      }
      {
        # Jellyfin listens on every address when the first entry is blank.
        assertion =
          lib.isList network.LocalNetworkAddresses
          && lib.all (address: lib.isString address && builtins.match "[^[:space:]]+" address != null) network.LocalNetworkAddresses;
        message = "Set idr.jellyfin.settings.network.LocalNetworkAddresses on ${unit} to a list of addresses or interface names.";
      }
    ];

    idr.jellyfin = {
      # The bootstrap phase overrides these, so the serving phase always
      # writes them back.
      settings.network = {
        AutoDiscovery = mkDefault false;
        BaseUrl = mkDefault "";
        EnableIPv6 = mkDefault true;
        IgnoreVirtualInterfaces = mkDefault false;
        LocalNetworkAddresses = mkDefault [];
      };
      prepare = [
        (hook "jellyfin-prepare" {
            inherit (runtime) state;
            shared = cfg.ha != null;
          }
          ./prepare.nu)
      ];
      bootstrap =
        hook "jellyfin-bootstrap" {
          url = runtime.localUrl;
          curl = "${pkgs.curl}/bin/curl";
        }
        ./bootstrap.nu;
    };
    idr.secrets-used = [admin.password] ++ certificate ++ rendered.secrets;
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) certificate ++ rendered.restartTargets);

    systemd.service = {
      wants = [admin.password.restartTarget];
      after = [admin.password.restartTarget];
      serviceConfig = {
        LoadCredential =
          ["admin:${admin.password.path}"]
          ++ map (secret: "certificate:${secret.path}") certificate
          ++ rendered.credentials;
        ExecStartPre = lib.mkBefore [(rendered.render "${runtime.directory}/settings.json")];
      };
    };
  };
}
