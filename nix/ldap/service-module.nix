top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib.types) secret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.ldap;
  mesh = config.idr.mesh;
  clients = lib.attrValues cfg.clients;
  peers = lib.filter (client: client.meshId != null && client.psk != null) clients;
  unit = config.systemd.unitName;
  runtime = "ldap-${unit}";
  directory = import ./directory.nix {
    inherit lib;
    instance =
      cfg
      // {
        clients = lib.mapAttrs (_: client:
          client
          // {
            passwords = lib.concatMap (s: lib.take 2 (top.idr-lib.passwordOverlap s)) client.passwords;
          })
        cfg.clients;
      };
  };
  inherit (directory) suffix;
  # Only the current and staged passwords belong to the shared declaration.
  # Each machine has its own expiry time for the previous password.
  previous = lib.mapAttrs' (name: s:
    lib.nameValuePair "previous-${name}" (lib.last (top.idr-lib.passwordOverlap s)))
  (lib.filterAttrs (name: s: lib.hasPrefix "password-" name && top.idr-lib.rotatingPassword s) directory.secrets);
  secrets = directory.secrets // previous;
  userType = types.submodule (import ./user.nix top);
  fields = removeAttrs (userType.getSubOptions []) ["_module" "passwordHashes"];
  defaults = _: member:
    lib.mapAttrs (_: lib.mkDefault) (lib.intersectAttrs fields member);
  volume = cfg.passwordVolume;
  persistent = volume != null;
  shared = persistent && mesh.enable;
  hasImage = shared && volume.client != null && volume.image != null && volume.mount == null;
  storage = "${unit}-storage";
  # An assertion refuses a missing client. It must not fail here first.
  attach = "${storage}-ceph-${toString volume.client}-attach";
  mount =
    if shared
    then "/srv/${runtime}"
    else volume.mount;
  check = lib.init mesh.declarations.directory.check ++ ["/run/${runtime}/loaded.json"];
  team = lib.filterAttrs (_: member: !(member.system or false)) top.idr-lib.team;
  server = pkgs.replaceVars ./slapd.conf {
    inherit suffix;
    readOnly =
      if persistent
      then "off"
      else "on";
    inherit (pkgs) openldap;
  };
  generate = pkgs.writers.writeNu "ldap-directory" (builtins.readFile ./password.nu + builtins.readFile ./directory.nu);
  load = pkgs.writers.writeNu "ldap-load" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.openldap pkgs.coreutils])];
  } (builtins.readFile ./password.nu + builtins.readFile ./load.nu);
  # Credential names stand in for the secret values during schema validation.
  contents = pkgs.runCommand "directory.ldif" {} ''
    mkdir data
    ${generate} ${pkgs.writers.writeJSON "entries.json" directory.entries} > "$out"
    ${pkgs.openldap}/bin/slapadd -f ${server} -b ${suffix} -l "$out"
    ${pkgs.openldap}/bin/slaptest -f ${server}
  '';
  label = "[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?";
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (top.idr-lib.blockSecretRotation "LDAP readers of ${unit} need overlapping passwords. Prepare a second password before switching clients."
      (lib.filter (s: !top.idr-lib.rotatingPassword s) (lib.mapAttrsToList (_: c: lib.head c.passwords) cfg.clients)))
  ];
  options.idr.ldap = {
    passwordVolume = mkOption {
      default = null;
      description = "Exclusive volume for user-managed passwords. On the mesh it is a Ceph RBD image and enables active/passive failover. Keep it configured on every candidate. Without the mesh it is a local mount.";
      type = types.nullOr (types.submodule {
        options = {
          user = mkOption {
            type = types.addCheck (types.strMatching "[a-z_][a-z0-9_-]*") (user: user != "root");
            description = "Dedicated non-root system account with the same UID on each candidate.";
          };
          client = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Ceph client configured in services.storage, for a directory on the mesh.";
          };
          image = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Exclusive RBD pool/image for the password database, for a directory on the mesh.";
          };
          mount = mkOption {
            type = types.nullOr (types.strMatching "(/[A-Za-z0-9_-][A-Za-z0-9._-]*)+");
            default = null;
            description = "Mount point of a dedicated local volume, for a directory without the mesh.";
          };
        };
      });
    };
    domain = mkOption {
      type = types.strMatching "${label}([.]${label})*";
      description = "Domain whose components form the directory suffix.";
      example = "example.com";
    };
    port = mkOption {
      type = types.port;
      default = 389;
      description = "LDAP port in the workload's network namespace.";
    };
    users = mkOption {
      type = types.attrsOf userType;
      default = {};
      description = "Directory users. Non-system team members supply defaults for each field.";
    };
    clients = mkOption {
      default = {};
      description = "Applications that can search the directory, each with its own reader account.";
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          meshId = mkOption {
            type = types.nullOr (types.strMatching "[0-9a-f]{12}");
            default = null;
            description = "Mesh service ID of the application. Omit it and psk for a reader in the directory's network namespace.";
          };
          psk = mkOption {
            type = types.nullOr secret;
            default = null;
            description = "Mesh preshared key shared with the application.";
          };
          passwords = mkOption {
            type = types.nonEmptyListOf secret;
            description = "Accepted bind passwords. The application receives the first. Trailing newlines are removed.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Import in the client service to set idr.ldap-client.${name} and configure any mesh peering.";
          };
        };
        config.module = let
          client = cfg.clients.${name};
        in
          lib.modules.importApply ./client.nix {
            inherit top name client;
            passwordChanges = persistent;
            inherit (cfg) port;
            baseDN = suffix;
            bindDN = directory.bindDN name;
            server = {
              inherit unit;
              inherit (mesh) id;
              inherit (config.idr.network) namespace;
              peer = mesh.peers.${client.meshId}.module;
            };
          };
      }));
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "LDAP service ${unit} needs a private network namespace. Set idr.mesh.id on a mesh machine or idr.network.join outside the mesh.";
      }
      {
        assertion = lib.all (client: (client.meshId == null) == (client.psk == null)) clients;
        message = "Set meshId and psk together for each mesh client of LDAP service ${unit}.";
      }
      {
        assertion = peers == [] || mesh.enable;
        message = "LDAP service ${unit} requires an enabled mesh for clients with meshId and psk.";
      }
      {
        assertion = !directory.mutable || persistent;
        message = "LDAP service ${unit} needs idr.ldap.passwordVolume for user-managed passwords.";
      }
      {
        assertion = !shared || hasImage;
        message = "LDAP service ${unit} on the mesh needs client and image in idr.ldap.passwordVolume, and no mount.";
      }
      {
        assertion = !persistent || shared || (volume.mount != null && volume.client == null && volume.image == null);
        message = "LDAP service ${unit} without the mesh needs mount in idr.ldap.passwordVolume, and no client or image.";
      }
      {
        assertion = !hasImage || config.services.storage.systemd.services ? "ceph-${volume.client}-attach";
        message = "LDAP service ${unit}: import the module of the Ceph client ${volume.client} in services.storage.";
      }
      {
        assertion = !hasImage || config.services.storage.idr.mesh.id != mesh.id;
        message = "LDAP service ${unit}: give services.storage the mesh ID of its Ceph client, which differs from the directory's.";
      }
      {
        assertion = lib.all (name: builtins.match "[a-zA-Z0-9_.-]+" name != null) (lib.attrNames cfg.clients);
        message = "idr.ldap.clients of service ${unit}: use letters, digits, dots, hyphens and underscores for reader names, which name the applications' secrets.";
      }
    ];
    idr.ldap.users = lib.mapAttrs defaults team;
    idr.mesh = lib.mkIf mesh.enable {
      peers = lib.mkMerge (map (client: {
          ${client.meshId} = {
            inherit (client) psk;
            inbound.ldap = {
              proto = "tcp";
              inherit (cfg) port;
            };
          };
        })
        peers);
      singleton = lib.mkIf persistent {
        enable = true;
        units = [storage attach];
        # The lease's readiness clock starts before RBD attachment. Allow
        # its full 180 seconds, then 60 to load the directory.
        healthTimeoutSeconds = lib.mkDefault 240;
      };
      declarations.directory = lib.mkIf persistent {
        file = contents;
        secrets = lib.attrValues directory.secrets;
      };
      healthChecks.ready.tcp.port = cfg.port;
      rolling.enable = lib.mkDefault (!persistent);
    };
    idr.telemetry.metrics.passwords = {
      format = "prometheus";
      file = "/run/${runtime}/passwords.prom";
    };
    idr.telemetry.alerts.idr-ldap.rules.IdrLdapPasswordsUnusable = lib.mapAttrsRecursive (_: lib.mkDefault) {
      expr = ''idr_ldap_unusable_passwords{source="${unit}"} > 0'';
      annotations.summary = "Declared passwords that LDAP ${unit} on {{ $labels.machine }} left out, because their secrets hold none: {{ $value }}. Its journal names the accounts at its last start.";
    };
    idr.secrets-used = lib.attrValues secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) (lib.attrValues secrets));

    # The image keeps a mesh connection of its own. Fencing the directory
    # would otherwise cut the old owner off while it flushes and detaches.
    services.storage = lib.mkIf hasImage {
      imports = [top.self.modules.service.mesh];
      idr.ceph-client.${volume.client}.rbd.maps.${volume.image}.mount.path = mount;
    };

    process.argv =
      [load contents server suffix "${pkgs.openldap}/libexec/slapd" "ldap://[::]:${toString cfg.port}"]
      ++ lib.optional persistent "${mount}/ldap"
      ++ lib.optionals shared check;
    notificationProtocol.systemd = !shared;
    systemd.service = {
      description = "OpenLDAP directory ${cfg.domain}";
      wants = lib.optional shared "${storage}.service";
      after = lib.optionals shared ["${storage}.service" "${attach}.service"];
      partOf = lib.optional shared "${attach}.service";
      serviceConfig = {
        ReadWritePaths = lib.optional persistent mount;
        DynamicUser = !persistent;
        User = lib.mkIf persistent volume.user;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        WorkingDirectory = "/run/${runtime}";
        LoadCredential = lib.mapAttrsToList (name: s: "${name}:${toString s.path}") secrets;
        ExecStartPre = lib.mkAfter (lib.optionals persistent [
          "+${pkgs.util-linux}/bin/mountpoint -q ${mount}"
          "+${pkgs.coreutils}/bin/install -d -m 0700 -o ${volume.user} ${mount}/ldap"
        ]);
        Type =
          if shared
          then "exec"
          else "notify";
        NotifyAccess = lib.mkIf (!shared) "all";
        AmbientCapabilities = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };
  };
}
