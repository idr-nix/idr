top: moduleArgs @ {
  inputs,
  config,
  pkgs,
  lib,
  options,
  ...
}: let
  inherit (top.idr-lib) isFileSource lab secretInputs;
  # Anyone can decrypt a lab file, and a lab machine can decrypt nothing else.
  otherFlavour =
    lib.unique (lib.filter (file: (lab.sibling file == file) != lab.enable)
      (map (secret: toString secret.sopsFile) (lib.attrValues (config.sops.secrets or {}))));
  isSopsSecret = source: source.sopsFile != null;
  isPrevious = source: (source.previousOf or null) != null;
  retained = lib.filterAttrs (_: isPrevious) sources;
  history = lib.getExe (pkgs.callPackage ./history {});
  stateDirectory = "nixos/idr-secret-history";
  invalidPrevious = lib.attrNames (lib.filterAttrs (_: source:
    isSopsSecret source || isFileSource source || source.exec != null || source.template != null || source.secrets != {})
  retained);
  # Those that idr-secrets.service generates.
  isGenerated = source: !(isSopsSecret source) && !(isFileSource source);
  groupOf = name: (reference name sources.${name}).group;
  # Files of their own outside the store, which an application keeps. The
  # machine gives them their group.
  keptFiles = lib.filterAttrs (_: source: isFileSource source && !(lib.hasPrefix "${builtins.storeDir}/" source.path)) sources;
  # Paths that tmpfiles.d would read as patterns or specifiers, or that its
  # quoting cannot hold.
  unsafePaths = lib.filter (path: builtins.match "/[^*?[\\%'\n]*" path == null) (lib.mapAttrsToList (_: source: source.path) keptFiles);
  misplacedPaths = lib.mapAttrsToList (_: source: source.path) (lib.filterAttrs (_: source: isFileSource source && (source.exec != null || source.template != null || source.secrets != {})) sources);
  missingGroups = lib.subtractLists (lib.mapAttrsToList (_: group: group.name) config.users.groups) (lib.unique (lib.filter (group: group != null) (lib.mapAttrsToList (_: source: source.group) sources)));
  # Inputs of generated sources that are no shell variable names, which the
  # generator's environment would refuse, printing their values, or that
  # would replace its $out or set Bash itself.
  invalidInputs = lib.concatLists (lib.mapAttrsToList (name: source:
    lib.optionals (!(isSopsSecret source))
    (map (variable: "${name}.secrets.${variable}")
      (lib.filter (variable: builtins.match "[A-Za-z_][A-Za-z0-9_]*" variable == null || variable == "out" || lib.hasPrefix "BASH" variable) (lib.attrNames source.secrets))))
  sources);
  # Sources by their reload and restart targets.
  byTarget = lib.listToAttrs (lib.concatLists (lib.mapAttrsToList (name: source:
    map (target: lib.nameValuePair target name) (with reference name source; [reloadTarget restartTarget]))
  sources));
  # The entries for secrets that a deployment changes, and the triggers
  # that it compares for them.
  deployed = entries: lib.filter (entry: byTarget ? ${entry.target} && !(keptFiles ? ${byTarget.${entry.target}})) entries;
  made = entry: [(madeFrom byTarget.${entry.target})];
  # What a secret is made from: its value as the SOPS file holds it, with the
  # key and format read from it, or its generator and what each input is made
  # from.
  madeFrom = name: let
    source = sources.${name};
    # As sops-nix reads it, also when it comes from the default.
    format = config.sops.secrets.${name}.format or source.format;
    # SOPS keeps a value's encrypted form while it changes other values or
    # the recipients, and renews it with the file's data key. Only a JSON
    # file is read here, which sops-nix reads as YAML too: for another, any
    # change of the file counts.
    held = lib.attrByPath (lib.splitString "/" source.key) null (lib.importJSON source.sopsFile);
  in
    builtins.toJSON (
      if isSopsSecret source
      then {
        file =
          if !(lib.isPath source.sopsFile)
          then toString source.sopsFile
          else if lib.hasSuffix ".json" (toString source.sopsFile) && lib.elem format ["json" "yaml"] && lib.isString held
          then held
          else builtins.hashFile "sha256" source.sopsFile;
        inherit (source) key;
        inherit format;
      }
      else if isFileSource source
      then {inherit (source) path;}
      # Rotation changes the current secret immediately. Only a change to
      # the retained bytes should reach a consumer of the previous value.
      else if isPrevious source
      then {previous = true;}
      else {
        generator = toString (generator source);
        # Each input by its file, and what that is made from.
        inputs =
          lib.mapAttrs (_: input: {
            path = toString input.path;
            from =
              if byTarget ? ${input.reloadTarget}
              then madeFrom byTarget.${input.reloadTarget}
              else null;
          })
          source.secrets;
      }
    );
  reference = top.idr-lib.secretAt;
  # The sources to provide: of the secrets declared, of those that modules
  # use, and of the inputs of generated ones. A secret that only names a
  # file provides nothing. Nothing is read back from these by name, so
  # which there are may depend on the values of options.
  provided = let
    visit = parents: secret:
      lib.optionals (secret ? source) (let
        inherit (secret.source) identity;
      in
        if lib.elem identity parents
        then throw "idr.secrets contains a dependency cycle at ${identity}"
        else [secret.source] ++ lib.concatMap (visit ([identity] ++ parents)) (secretInputs secret.source));
  in
    visit [];
  # A secret declared under its own name is the machine's own, and its
  # declaration decides what it is made from. An entry that is another
  # secret is an alias of it. Like a secret that a module uses, an alias is
  # provided only when the machine does not declare its name itself.
  own = lib.filterAttrs (name: secret: (secret.source.identity or null) == name) config.idr.secrets;
  declared = lib.concatMap provided (lib.attrValues own);
  names = lib.genAttrs (map (source: source.identity) declared) (_: null);
  taken = lib.concatMap provided (lib.attrValues (removeAttrs config.idr.secrets (lib.attrNames own)) ++ config.idr.secrets-used);
  used = lib.filter (source: !(names ? ${source.identity})) taken;
  flattened = map (source: lib.nameValuePair source.identity source) (declared ++ used);
  sources = lib.listToAttrs flattened;
  # What tells two sources of one name apart, without comparing the machines
  # that they list as recipients. Of a file, the options that it ignores do
  # not count, such as its key, which defaults to the option's name.
  fingerprint = source:
    builtins.toJSON (
      if isFileSource source
      then {inherit (source) path group;}
      else if isPrevious source
      then {
        previousOf = toString source.previousOf.path;
        inherit (source) retainFor group;
      }
      else {
        inherit (source) key format path exec template group;
        sopsFile = toString source.sopsFile;
        inputs = lib.mapAttrs (_: input: toString input.path) source.secrets;
      }
    );
  conflicting = lib.attrNames (lib.filterAttrs (_: same: lib.length (lib.unique (map fingerprint same)) > 1) (lib.groupBy (source: source.identity) (declared ++ taken)));
  sopsSources = lib.filterAttrs (_: isSopsSecret) sources;
  # sops-nix must know the fields at evaluation. A legacy document can
  # lack the predecessor entirely. The build reads the full metadata and
  # rejects a disagreement before either generation can be installed.
  issuerOf = source: let
    input = source.previousOf.source or {};
    owner = input.rotationKey or null;
    inherit (owner) file key public;
    field = "${key}_previous" + lib.optionalString public "_pub_unencrypted";
    json = lib.hasSuffix ".json" (toString file);
    data = lib.importJSON file;
    yaml = "\n" + builtins.readFile file;
    yamlField = k: lib.any (name: lib.hasInfix "\n${name}:" yaml) [k (builtins.toJSON k) "'${lib.replaceStrings ["'"] ["''"] k}'"];
    present =
      source.retainFor
      > 0
      && builtins.pathExists file
      && (
        if json
        then (data."${key}_generation_unencrypted".history or false) && data ? ${field}
        else yamlField "${key}_previous_at_unencrypted" && yamlField field
      );
    name = "idr-previous-${top.idr-lib.shortHash 24 input.identity}";
  in
    if !(owner.history or false)
    then null
    else
      assert lib.assertMsg (!public || json) "Published public keys require a JSON SOPS file."; {
        inherit file key public;
        path =
          if !present
          then null
          else if public
          then pkgs.writeText "idr-previous-public" data.${field}
          else config.sops.secrets.${name}.path;
        sops = lib.optionalAttrs (present && !public) {
          ${name} =
            {
              sopsFile = file;
              key = field;
              mode = "0400";
            }
            // lib.optionalAttrs (input.format != null) {inherit (input) format;};
        };
      };
  issuers = lib.mapAttrs (_: issuerOf) retained;
  privateSources = lib.filterAttrs (_: source: source.group == null) sources;
  # The script that generates a secret from its inputs.
  generator = template: let
    vars = lib.mapAttrsToList (name: secret: "\$${name}") template.secrets;
  in
    pkgs.writeScript "mk-secret.sh" (
      if template.template != null
      then ''
        printf '%s' ${lib.escapeShellArg template.template} \
          | ${pkgs.gettext}/bin/envsubst ${lib.escapeShellArg (lib.concatStringsSep " " vars)}
      ''
      else if template.exec != null
      then template.exec
      else
        import ./environment-file.nix {
          inherit pkgs lib;
          names = builtins.attrNames template.secrets;
        }
    );
  certificates = import ./certificates.nix {
    inherit top lib pkgs;
    files =
      lib.mapAttrs (name: source: toString (reference name source).path) sopsSources
      // config.idr.secrets-certificates;
  };
in {
  key = toString ./nixos-module.nix;

  imports = [
    top.self.modules.nixos.private-groups
    (lib.modules.importApply ./services.nix top)
  ];

  options.idr = {
    lab.enable = lib.mkOption {
      type = lib.types.bool;
      readOnly = true;
      default = lab.enable;
      defaultText = lib.literalExpression "top.idr-lib.lab.enable";
      description = ''
        Whether this is a lab machine: one of the project's lab flavour, which
        reads lab files in place of the project's SOPS files and runs without
        access to its secrets. Use it where a lab machine needs another
        configuration, such as another provider for a key that has no lab
        value.
      '';
    };
    migrateSecretGroupsOnBoot = lib.mkEnableOption "moving active private groups of runtime secrets from GIDs 400–999 to idr.privateIdRange at boot";
    secrets = lib.mkOption {
      description = ''
        Secrets by name, each declared by how it is derived from SOPS or exec scripts, and read
        from here with its runtime path and access control metadata.
        A secret reference makes the name an alias of that secret.
      '';
      type = lib.types.lazyAttrsOf (top.idr-lib.types.secretNamed (name: name));
      default = {};
      example = lib.literalExpression ''
        {
          foo1 = {
            key = "foo";
            sopsFile = ./secrets.enc.yaml;
          };
          foo2 = {
            secrets.foo1 = config.idr.secrets.foo1;
          };
          foo3 = {
            exec = "printf '%s' \"$foo2\"";
            secrets.foo2 = config.idr.secrets.foo2;
          };
          foo4 = {
            template = "Substitute variables $FOO1 and $FOO2 via envsubst";
            secrets.FOO1 = config.idr.secrets.foo1;
            secrets.FOO2 = config.idr.secrets.foo2;
          };
        }
      '';
    };
    secrets-local-files = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      internal = true;
      description = "Secret files published only on this machine. Containers cannot inherit them or generators that need them.";
    };
    secrets-history-directory = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      internal = true;
      readOnly = true;
      description = "The private history directory that a container's host preserves across root resets.";
      default =
        if retained == {}
        then null
        else "/var/lib/${stateDirectory}";
      defaultText = "The secret history directory when a previous value is retained.";
    };
    secrets-certificates = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      internal = true;
      description = "Further files with certificates whose expiry the machine measures with that of the SOPS secrets, by a name for the alert. A unit that replaces such a file wants idr-secrets-certificates.service.";
    };
    secrets-sops-groups = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      internal = true;
      description = "Private groups by SOPS source name, including those inherited from a container's host.";
    };
    secrets-used = lib.mkOption {
      description = ''
        Secrets that modules use, such as those that their options take. The machine provides
        these and the secrets of idr.secrets, so a module lists here every secret that may have
        been written in place as a source.
      '';
      type = lib.types.listOf lib.types.raw;
      default = [];
    };
    secrets-rotation-blocked = lib.mkOption {
      type = lib.types.listOf lib.types.raw;
      default = [];
      internal = true;
      description = "Credentials whose consumers require a coordinated migration.";
    };
    secrets-issuer-retention = lib.mkOption {
      type = lib.types.listOf lib.types.raw;
      default = [];
      internal = true;
      description = "Minimum trust retention in seconds requested by local certificate issuers.";
    };
    secrets-generators = lib.mkOption {
      type = lib.types.listOf lib.types.raw;
      default = lib.concatMap top.idr-lib.secretGenerationRequests (declared ++ used);
      defaultText = "Generation rules of machine and service secrets.";
      internal = true;
      readOnly = true;
      description = "Persistent credentials generated by the owning project.";
    };
    secrets-sops-files = lib.mkOption {
      description = "SOPS files this machine reads secrets from, each with the machines of other projects its source names as recipients.";
      internal = true;
      readOnly = true;
      type = lib.types.listOf lib.types.raw;
      # Not deduplicated: comparing machine configurations would evaluate them.
      default =
        lib.mapAttrsToList (_: source: {
          file = source.sopsFile;
          inherit (source) recipientMachines;
          reader = true;
        })
        sopsSources
        ++ map (entry: entry // {reader = false;}) config.idr.secrets-recipients;
      defaultText = "The SOPS files of idr.secrets, including nested sources, and of idr.secrets-recipients.";
    };
    secrets-recipients = lib.mkOption {
      description = ''
        SOPS files that other machines read, such as a gateway's, each as
        {file, recipientMachines}: the file, and the machines of other
        projects that its source names as recipients. This machine does not
        read them.
      '';
      type = lib.types.listOf lib.types.raw;
      default = [];
    };
    secrets-reloads = lib.mkOption {
      description = ''
        Services that a deployment reloads itself, and waits for, when what a
        secret they use is made from changes, each as {target, service}: the
        secret's reload target and the service's name. Reloads that a target
        propagates cannot fail the deployment.
      '';
      type = lib.types.listOf lib.types.raw;
      default = [];
    };
    secrets-restarts = lib.mkOption {
      description = ''
        Services that restart for a changed secret, each as {target,
        service}: the secret's restart target and the service's name, and
        `enable = false` for an entry that a value of the service leaves out. A
        deployment that changes what the secret is made from restarts the
        service itself, and waits for it. A program that writes a file that
        the machine does not make restarts the services listed for the file
        itself, and the machine those of a secret that it generates from the
        file anew.
      '';
      type = lib.types.listOf lib.types.raw;
      default = [];
    };
    secrets-restarted = lib.mkOption {
      description = ''
        The units of the services in idr.secrets-restarts, by restart
        target: those that a program which writes the secret restarts.
      '';
      internal = true;
      readOnly = true;
      # Lazy: an entry's `enable` may depend on the service's own unit.
      type = lib.types.lazyAttrsOf (lib.types.listOf lib.types.str);
      default = lib.mapAttrs (_: entries: lib.unique (lib.concatMap (entry: lib.optional (entry.enable or true) "${entry.service}.service") entries)) (lib.groupBy (entry: entry.target) config.idr.secrets-restarts);
      defaultText = "The units of the enabled entries of idr.secrets-restarts, by target.";
    };
    secrets-restart-triggers = lib.mkOption {
      description = ''
        The restartTriggers that idr.secrets-restarts gives each service:
        what the secrets that a deployment changes are made from. A module
        that forces a service's restartTriggers includes these.
      '';
      internal = true;
      readOnly = true;
      # Lazy: an entry's `enable` may depend on the service's own unit.
      type = lib.types.lazyAttrsOf (lib.types.listOf lib.types.str);
      default = lib.mapAttrs (_: lib.concatMap (entry: lib.optionals (entry.enable or true) (made entry))) (lib.groupBy (entry: entry.service) (deployed config.idr.secrets-restarts));
      defaultText = "What the secrets of the enabled entries of idr.secrets-restarts that a deployment changes are made from, by service.";
    };
  };
  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = otherFlavour == [];
          message =
            if lab.enable
            then "A lab machine reads lab files only, and not ${lib.concatStringsSep ", " otherFlavour}. Declare the secret in idr.secrets, or name its file with top.idr-lib.lab.file."
            else "Everyone can decrypt a lab file, and this is no lab machine: ${lib.concatStringsSep ", " otherFlavour}.";
        }
      ];
    }
    (lib.mkIf lab.enable {
      # It issues what generate.acme declares, in place of a public authority.
      security.pki.certificateFiles = [lab.root.caCert];
    })
    (lib.optionalAttrs (options ? idr.telemetry && options ? sops) {
      # The collector's configuration uses secrets and depends on the list
      # of sources. Claim these names independently of the secrets in use.
      idr.telemetry.sources.idr-secrets = {
        units =
          ["idr-secrets.service" "idr-secrets-notify.service" "idr-secrets-expire.service" "idr-secrets-certificates.service" "idr-secrets-certificates.timer"]
          ++ lib.optional config.sops.useSystemdActivation "sops-install-secrets.service";
        metrics.certificates = {
          format = "prometheus";
          file = certificates.metrics;
        };
        alerts.idr-secrets-certificates.rules = lib.mapAttrsRecursive (_: lib.mkDefault) (import ./alerts.nix);
        alerts.idr-secret-history = lib.mkIf (retained != {}) {
          language = "logql";
          rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
            IdrSecretHistoryFailed = {
              expr = ''sum by (machine, phase) (count_over_time({source="idr-secrets"} |= "idr-secret-history" | json | event="idr-secret-history" | success="false" | __error__="" [5m])) > 1'';
              annotations.summary = "Secret rotation failed repeatedly on {{ $labels.machine }}. A previous credential may still be in use.";
            };
            IdrSecretHistorySlow = {
              expr = ''sum by (machine, phase) (count_over_time({source="idr-secrets"} |= "idr-secret-history" | json | event="idr-secret-history" | phase!="wait" | seconds > 10 or cpu > 1 | __error__="" [5m])) > 0'';
              annotations.summary = "Secret rotation phase {{ $labels.phase }} on {{ $labels.machine }} took over 10 seconds or used over one CPU second.";
            };
          };
        };
      };
      systemd = lib.mkIf config.idr.telemetry.collecting {
        services.idr-secrets-certificates = certificates.service;
        timers.idr-secrets-certificates = certificates.timer;
      };
    })
    {
      # Containers also install SOPS inputs of host-only services. Merge by
      # source so an input declared in both places has just one owner.
      idr.secrets-sops-groups = lib.mapAttrs (name: _: groupOf name) (builtins.intersectAttrs sopsSources privateSources);
      idr.privateGroups =
        lib.mapAttrsToList (name: group: {
          name = group;
          owner = "SOPS secret ${name}";
          migrateOnBoot = config.idr.migrateSecretGroupsOnBoot;
        })
        config.idr.secrets-sops-groups
        ++ lib.mapAttrsToList (name: source: {
          name = groupOf name;
          owner = "secret ${name}";
          # Files kept by an application can outlive the machine's root.
          migrateOnBoot = config.idr.migrateSecretGroupsOnBoot && !isFileSource source;
        }) (removeAttrs privateSources (lib.attrNames sopsSources));

      systemd.tmpfiles.rules =
        lib.optional (sources == {}) "R /run/idr-secrets - - - -"
        ++ lib.optionals (retained == {}) [
          "R /var/lib/${stateDirectory} - - - -"
          "r /run/idr-secrets-expiry.json - - - -"
          "r /run/idr-secrets-published.json - - - -"
        ];

      assertions = lib.optionals (sources != {}) [
        {
          assertion = options ? sops;
          message = "sops module must be imported.";
        }
        {
          assertion =
            lib.all
            (name: isSopsSecret sources.${name} || !(builtins.elem name [".out" ".secret" ".ignore" ".input-hashes"]))
            (builtins.attrNames sources);
          message = "Generated idr.secrets names must not be .out, .secret, .ignore, or .input-hashes.";
        }
        {
          assertion = conflicting == [];
          message = "idr.secrets: these names are given to different secrets: ${lib.concatStringsSep ", " conflicting}. A nested source is named <parent>-<variable>. A secret of another machine keeps its name: pass idr-lib.secretSourceOf <secret> instead, which gets a name on this machine.";
        }
        {
          assertion = invalidPrevious == [];
          message = "idr.secrets: previousOf is a source by itself. Remove sopsFile, path, exec, template and secrets from: ${lib.concatStringsSep ", " invalidPrevious}";
        }
        {
          assertion = invalidInputs == [];
          message = "idr.secrets: inputs are environment variables, so their names must be letters, digits and _, not starting with a digit, and neither out nor BASH...: ${lib.concatStringsSep ", " invalidInputs}";
        }
        {
          assertion = misplacedPaths == [];
          message = "idr.secrets: without sopsFile, path names a file of its own, which takes no exec, template or secrets: ${lib.concatStringsSep ", " misplacedPaths}";
        }
        {
          assertion = unsafePaths == [];
          message = "idr.secrets: a file of its own needs an absolute path without *, ?, [, \\, %, ' or a line break: ${lib.concatStringsSep ", " unsafePaths}";
        }
        {
          assertion = missingGroups == [];
          message = "idr.secrets: these groups do not exist in users.groups: ${lib.concatStringsSep ", " missingGroups}";
        }
      ];
    }

    (lib.mkIf (sources != {}) (lib.optionalAttrs (options ? sops) {
      # A kept file gets its group at boot and at each deployment, and the
      # application can create it in a directory of the group. A directory
      # that exists keeps its owner and mode. Below one that an unprivileged
      # user owns, tmpfiles refuses the file and only logs that.
      systemd.tmpfiles.settings.idr-secrets = lib.mkIf (keptFiles != {}) (
        lib.mapAttrs (_: names: {
          "d-" = {
            mode = ":2770";
            # One of their groups when several files share the directory.
            group = ":${groupOf (lib.head names)}";
          };
        }) (lib.groupBy (name: dirOf keptFiles.${name}.path) (lib.attrNames keptFiles))
        // lib.mapAttrs' (name: source: lib.nameValuePair source.path {"z-".group = groupOf name;}) keptFiles
      );

      # The system starts every secret's targets, so that a change reaches
      # consumers through them also when nothing else starts the targets of
      # the secrets a consumer's secret is made from.
      systemd.targets =
        lib.concatMapAttrs
        (name: secret: {
          "op-key-${name}-reload" = rec {
            wantedBy = ["multi-user.target"] ++ after;
            after = lib.optionals (!isSopsSecret secret) (lib.mapAttrsToList (name: s: s.reloadTarget) secret.secrets);
            partOf = after;
            unitConfig.ReloadPropagatedFrom = after;
          };
          "op-key-${name}-restart" = rec {
            wantedBy = ["multi-user.target"] ++ after;
            after = lib.optionals (!isSopsSecret secret) (lib.mapAttrsToList (name: s: s.restartTarget) secret.secrets);
            partOf = after;
          };
        })
        sources;

      # One sleeper for the earliest outstanding deadline. Only root can
      # ask the system manager to regenerate secrets when it expires.
      systemd.services.idr-secrets-expire = lib.mkIf (retained != {}) {
        description = "Expire retained secrets";
        after = ["idr-secrets-notify.service"];
        unitConfig.ConditionPathExists = "/run/idr-secrets-expiry.json";
        path = [config.systemd.package];
        serviceConfig = {
          Type = "exec";
          ExecStart = "${history} wait";
          Restart = "on-failure";
          RestartSec = "5s";
          NoNewPrivileges = true;
          CapabilityBoundingSet = "";
          PrivateTmp = true;
          ProtectSystem = "strict";
          RestrictAddressFamilies = ["AF_UNIX"];
        };
      };

      systemd.services.idr-secrets = let
        templateSecrets = lib.filterAttrs (_: isGenerated) sources;
        templateNames = builtins.attrNames templateSecrets;
        outputPaths = lib.mapAttrs (name: source: (reference name source).path) templateSecrets;
        # Only the dependency index uses paths as attribute names. Keep
        # store references on the paths passed to the generators.
        inputPaths = lib.mapAttrs (_: source: map (s: builtins.unsafeDiscardStringContext (toString s.path)) (secretInputs source)) templateSecrets;
        isDependency = producer: consumer: lib.elem outputPaths.${producer} inputPaths.${consumer};
        templateOrder = lib.toposort isDependency templateNames;
        orderedTemplateNames =
          if lib.any (name: isDependency name name) templateNames || templateOrder ? cycle
          then throw "idr.secrets contains a dependency cycle"
          else templateOrder.result;
        # Alternate ordinary generators with history batches. A dependency
        # can stay in the same batch because it already comes first there.
        # Independent services then share one history read and durable write.
        phases = lib.mapAttrs' (name: source: let
          earliest = lib.foldl' lib.max 0 (map (path: phases.${path} or 0) inputPaths.${name});
          same = (lib.mod earliest 2 == 1) == isPrevious source;
        in
          lib.nameValuePair outputPaths.${name} (
            if same
            then earliest
            else earliest + 1
          ))
        templateSecrets;
        batches = lib.groupBy (name: toString phases.${outputPaths.${name}}) orderedTemplateNames;
        steps =
          if retained == {}
          then orderedTemplateNames
          else
            lib.concatMap (phase: let
              names = batches.${phase};
            in
              if retained ? ${lib.head names}
              then [names]
              else names)
            (lib.naturalSort (lib.attrNames batches));
        retain = names: let
          # Forced replacement also invalidates history of a file derived
          # from the replaced key, even on a machine that missed the reset.
          resets = name:
            lib.concatMap (s:
              lib.optional ((s.rotationKey or null) != null) {
                inherit (s.rotationKey) file key;
              })
            (provided retained.${name}.previousOf);
          settings = pkgs.writeText "idr-secret-history.json" (builtins.toJSON {
            active = map (name: outputPaths.${name}) (lib.attrNames retained);
            jobs =
              map (name: let
                source = retained.${name};
                parent = source.previousOf;
              in {
                input = parent.path;
                output = outputPaths.${name};
                origin = parent.reloadTarget;
                reset = resets name;
                issuer = lib.mapNullable (i: removeAttrs i ["sops"]) issuers.${name};
                group = groupOf name;
                inherit (source) retainFor;
                optional = (parent.source.sopsFile or null) == null;
              })
              names;
          });
          plan =
            if lib.any (name: resets name != []) names
            then
              pkgs.runCommand "idr-secret-history.json" {} ''
                ${pkgs.writers.writeNu "idr-secret-origin" (builtins.readFile ./origin.nu)} ${settings} > "$out"
              ''
            else settings;
        in ''
          printf '%s\n' ${lib.escapeShellArgs (map (name: "/${name}") names)} >> "$RUNTIME_DIRECTORY/.ignore"
          ${history} apply ${plan}
        '';
      in rec {
        wantedBy =
          ["sysinit.target" "sysinit-reactivation.target"]
          ++ (lib.flatten
            (lib.mapAttrsToList
              (name: template: ["op-key-${name}-reload.target" "op-key-${name}-restart.target"])
              templateSecrets));
        before = wantedBy;
        partOf = wantedBy;
        requires = lib.optional (config.systemd.services ? sops-install-secrets) "sops-install-secrets.service";
        # The secrets' groups exist only once the system has created them. An
        # input that an application keeps can lie on any local mount. Without
        # one, a local mount can itself wait for these secrets, as for a key.
        after =
          requires
          ++ lib.optional (lib.any (path: !(lib.hasPrefix "/run/" path || lib.hasPrefix "${builtins.storeDir}/" path)) (lib.concatLists (lib.attrValues inputPaths))) "local-fs.target"
          ++ ["systemd-sysusers.service" "userborn.service"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          RuntimeDirectory = "idr-secrets";
          RuntimeDirectoryMode = "0751";
          RuntimeDirectoryPreserve = true;
          StateDirectory = lib.mkIf (retained != {}) stateDirectory;
          StateDirectoryMode = lib.mkIf (retained != {}) "0700";
          UMask = "0077";
          Group = config.users.groups.keys.name;
        };
        unitConfig = {
          DefaultDependencies = "no";
          # A writer can supply a reference with its own target and no
          # declared source. Observe it here, without reloading readers
          # of the previous file at every change of the current one.
          ReloadPropagatedFrom =
            lib.mapAttrsToList (name: _: "op-key-${name}-reload.target") sources
            ++ lib.unique (lib.filter (target: !(byTarget ? ${target}))
              (lib.mapAttrsToList (_: source: source.previousOf.reloadTarget) retained));
        };
        path = with pkgs; [gettext bash ripgrep findutils diffutils coreutils];
        restartIfChanged = true;
        script = ''
          set -euo pipefail
          # Wait for a running notification, which has already read some
          # secrets. A queued retry is also "activating" but ordered after
          # this service, so waiting for it would deadlock the switch.
          while [[ "$(${config.systemd.package}/bin/systemctl show --property=SubState --value idr-secrets-notify.service)" == start* ]]; do
            sleep 0.1
          done
          trap 'rm -rf "$RUNTIME_DIRECTORY/.out" "$RUNTIME_DIRECTORY/.secret"' EXIT
          rm -rf "$RUNTIME_DIRECTORY/.out" "$RUNTIME_DIRECTORY/.secret"
          mkdir -p "$RUNTIME_DIRECTORY/.input-hashes"
          rm -f "$RUNTIME_DIRECTORY/.ignore" "$RUNTIME_DIRECTORY/.input-hashes/.ignore"
          touch "$RUNTIME_DIRECTORY/.ignore" "$RUNTIME_DIRECTORY/.input-hashes/.ignore"

          ${lib.concatStringsSep "\n" (map (templateName:
            if lib.isList templateName
            then retain templateName
            else let
              template = templateSecrets.${templateName};
              group = groupOf templateName;
              mkSecret = generator template;
              # Inputs that the machine does not install from SOPS may not
              # exist yet, as a file that an application keeps at boot: the
              # secret is generated once they do, when their reload targets
              # reload.
              awaited = lib.filter (input: let
                source = byTarget.${input.reloadTarget} or null;
              in
                source != null && !(isSopsSecret sources.${source}))
              (lib.attrValues template.secrets);
            in ''
              echo "/${templateName}" >> "$RUNTIME_DIRECTORY/.ignore"
              echo "/${templateName}" >> "$RUNTIME_DIRECTORY/.input-hashes/.ignore"

              if ! { ${lib.concatStringsSep " && " (map (input: "[[ -f ${lib.escapeShellArg (toString input.path)} ]]") awaited ++ ["true"])}; }; then
                echo ${lib.escapeShellArg "${templateName} waits for its inputs"} >&2
              else

              idr_secret_bindings=()
              ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: secret: ''
                  idr_secret_value="$(cat ${lib.escapeShellArg "${secret.path}"} && printf '.')"
                  idr_secret_value="''${idr_secret_value%.}"
                  idr_secret_bindings+=(${lib.escapeShellArg "${name}="}"$idr_secret_value")
                '')
                template.secrets)}

              if ! [[ -f "$RUNTIME_DIRECTORY/.input-hashes/${templateName}" ]]; then
                touch "$RUNTIME_DIRECTORY/.input-hashes/${templateName}"
              fi

              inputs_hash="$(printf '%s\0' "''${idr_secret_bindings[@]}" ${lib.escapeShellArg mkSecret} | sha256sum)"
              previous_inputs_hash="$(cat "$RUNTIME_DIRECTORY/.input-hashes/${templateName}")"
              if [[ "$inputs_hash" != "$previous_inputs_hash" || ! -f "$RUNTIME_DIRECTORY/${templateName}" ]]; then
                # A generator may write $out with any mode, so only root may enter
                # its directory.
                mkdir -m 0700 "$RUNTIME_DIRECTORY/.out"
                out="$RUNTIME_DIRECTORY/.out/secret"
                (
                  set -- "''${idr_secret_bindings[@]}"
                  unset idr_secret_bindings
                  export out "$@"
                  exec ${pkgs.bash}/bin/bash -euo pipefail ${mkSecret}
                ) > "$RUNTIME_DIRECTORY/.secret"
                if [[ -f "$out" ]]; then
                  chown root:root "$out"
                  chmod 0600 "$out"
                  mv "$out" "$RUNTIME_DIRECTORY/.secret"
                fi
                rm -rf "$RUNTIME_DIRECTORY/.out"
                chown ${lib.escapeShellArg "root:${group}"} "$RUNTIME_DIRECTORY/.secret"
                chmod 0600 "$RUNTIME_DIRECTORY/.secret"

                if ! cmp -s "$RUNTIME_DIRECTORY/.secret" "$RUNTIME_DIRECTORY/${templateName}"; then
                  chmod 0440 "$RUNTIME_DIRECTORY/.secret"
                  mv -Tf "$RUNTIME_DIRECTORY/.secret" "$RUNTIME_DIRECTORY/${templateName}"
                fi

                echo -n "$inputs_hash" > "$RUNTIME_DIRECTORY/.input-hashes/${templateName}"
              fi

              chown ${lib.escapeShellArg "root:${group}"} "$RUNTIME_DIRECTORY/${templateName}"
              chmod 0440 "$RUNTIME_DIRECTORY/${templateName}"
              fi
            '')
          steps)}

           if rg --hidden --glob '!.ignore' "$RUNTIME_DIRECTORY" --files; then
             rg --hidden --glob '!.ignore' "$RUNTIME_DIRECTORY" --files | xargs --no-run-if-empty rm
           fi

          ${config.systemd.package}/bin/systemctl --no-block start idr-secrets-notify.service
        '';
        reload = script;
      };

      # Consumers reload or restart when a secret's bytes change: a SOPS
      # secret, which sops-nix's systemd unit installs after NixOS reads its
      # restart lists, or a generated one, also when only its generator
      # changed. Notify after generation finishes: notifications can restart
      # the generator.
      systemd.services.idr-secrets-notify = let
        # A kept file's changes are its application's.
        notified = lib.filterAttrs (_: source: isGenerated source || isSopsSecret source && config.sops.useSystemdActivation) sources;
        listed = lib.groupBy (entry: entry.target) config.idr.secrets-restarts;
      in {
        after = ["idr-secrets.service"];
        path = [pkgs.coreutils] ++ lib.optional (retained != {}) config.systemd.package;
        serviceConfig = {
          Type = "oneshot";
          RuntimeDirectory = "idr-secrets-notify";
          RuntimeDirectoryMode = "0700";
          RuntimeDirectoryPreserve = true;
          UMask = "0077";
          # Until every generator has succeeded and systemd has the jobs,
          # leave a due deadline in place for the waiter's retry.
          ExecStartPost = lib.mkIf (retained != {}) ["${history} schedule /var/lib/${stateDirectory}"];
          Restart = lib.mkIf (retained != {}) "on-failure";
          RestartSec = lib.mkIf (retained != {}) "5s";
        };
        # Each secret's record, of its hash, its generator and what it is made
        # from, changes as one and only once systemd has the jobs, so that a
        # failed run is repeated.
        script = ''
          set -euo pipefail
          restart_targets=()
          reload_targets=()
          restarted=()
          late_units=()
          declare -A late_environments=()
          records=()
          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: source: let
              file = (reference name source).path;
              target = (reference name source).restartTarget;
              # Changed inputs reach a generated secret's consumers through
              # their own targets, which these follow; only a changed
              # generator, or inputs bound anew, need notifying here.
              generated = !(isSopsSecret source) && !(isPrevious source);
              identity = builtins.toJSON {
                generator = toString (generator source);
                inputs = lib.mapAttrs (_: input: toString input.path) source.secrets;
              };
              # A generated secret that changes while what it is made from
              # does not has an input that the machine does not make: no
              # deployment restarts the secret's services then, so its writer
              # does.
              services = lib.optionals (isGenerated source) (config.idr.secrets-restarted.${target} or []);
              made = lib.optionalString (services != []) (builtins.hashString "sha256" (madeFrom name));
              # Also those that do not restart for the secret: they too may
              # have failed to start without it.
              consumers = lib.optionals (isGenerated source) (map (entry: "${entry.service}.service") (listed.${target} or []));
            in ''
              record="$RUNTIME_DIRECTORY/"${lib.escapeShellArg "${name}.record"}
              identity=${lib.escapeShellArg (lib.optionalString generated identity)}
              made=${lib.escapeShellArg made}
              if [[ -f ${lib.escapeShellArg file} ]]; then
                inputs_hash=$(sha256sum < ${lib.escapeShellArg file})
                previous_inputs_hash=""
                previous_identity=""
                previous_made=""
                if [[ -f "$record" ]]; then
                  { IFS= read -r previous_inputs_hash || true; IFS= read -r previous_identity || true; IFS= read -r previous_made || true; } < "$record"
                fi
                records+=("$record" "$inputs_hash" "$identity" "$made")
                changed=${
                if generated
                then ""
                else "1"
              }
                if [[ "$previous_identity" != "$identity" ]]; then
                  changed=1
                fi
                if [[ -n "$previous_inputs_hash" && "$previous_inputs_hash" != "$inputs_hash" ]]; then
                  if [[ -n "$changed" ]]; then
                    restart_targets+=(${lib.escapeShellArg "op-key-${name}-restart.target"})
                    reload_targets+=(${lib.escapeShellArg "op-key-${name}-reload.target"})
                  fi
                  if [[ -n "$made" && "$previous_made" == "$made" ]]; then
                    restarted+=(${lib.escapeShellArgs services})
                  fi
                  ${lib.optionalString (consumers != []) ''
                if [[ "$previous_inputs_hash" == absent ]]; then
                  line=${lib.escapeShellArg "EnvironmentFiles=${file} (ignore_errors=no)"}
                  late_environments["$line"]=1
                  late_units+=(${lib.escapeShellArgs consumers})
                fi
              ''}
                fi
              ${lib.optionalString (isGenerated source) ''
                else
                  # Without a record, a late first value would pass for one
                  # that was there before its consumers started.
                  records+=("$record" absent "$identity" "$made")
              ''}
              fi
            '')
            notified)}

          # Services that failed because systemd could not load an environment
          # that has now come. One that was stopped, or whose own commands
          # failed, is in another state or has another result.
          missed=()
          if [[ ''${#late_units[@]} -gt 0 ]]; then
            shown="$(${config.systemd.package}/bin/systemctl show --property=Id,SubState,Result,EnvironmentFiles "''${late_units[@]}")"
            unit="" down="" unloaded="" required=""
            while IFS= read -r line; do
              case "$line" in
                Id=*) unit="''${line#Id=}" ;;
                SubState=failed | SubState=auto-restart*) down=1 ;;
                Result=resources | Result=start-limit-hit) unloaded=1 ;;
                EnvironmentFiles=*)
                  if [[ -n "''${late_environments["$line"]:-}" ]]; then
                    required=1
                  fi
                  ;;
                # An empty line ends each unit.
                "")
                  if [[ -n "$down" && -n "$unloaded" && -n "$required" ]]; then
                    missed+=("$unit")
                  fi
                  unit="" down="" unloaded="" required=""
                  ;;
              esac
            done <<< "$shown"$'\n'
          fi

          if [[ ''${#restart_targets[@]} -gt 0 ]]; then
            ${config.systemd.package}/bin/systemctl --no-block try-restart "''${restart_targets[@]}"
            ${config.systemd.package}/bin/systemctl --no-block try-reload-or-restart "''${reload_targets[@]}"
          fi
          if [[ ''${#restarted[@]} -gt 0 ]]; then
            ${config.systemd.package}/bin/systemctl --no-block try-restart "''${restarted[@]}"
          fi
          if [[ ''${#missed[@]} -gt 0 ]]; then
            echo "starting services that failed without their environment: ''${missed[*]}"
            # Their attempts may have used up the start limit.
            ${config.systemd.package}/bin/systemctl reset-failed "''${missed[@]}"
            ${config.systemd.package}/bin/systemctl --no-block start "''${missed[@]}"
          fi
          for ((i = 0; i < ''${#records[@]}; i += 4)); do
            printf '%s\n%s\n%s\n' "''${records[i + 1]}" "''${records[i + 2]}" "''${records[i + 3]}" > "''${records[i]}.new"
            mv -f "''${records[i]}.new" "''${records[i]}"
          done
        '';
      };

      sops.secrets =
        lib.mapAttrs
        (name: secret:
          {
            inherit (secret) sopsFile key;
            group = groupOf name;
            mode = "0440";
            reloadUnits = secret.reloadUnits ++ lib.optional (!config.sops.useSystemdActivation) "op-key-${name}-reload.target";
            restartUnits = secret.restartUnits ++ lib.optional (!config.sops.useSystemdActivation) "op-key-${name}-restart.target";
          }
          // lib.optionalAttrs (secret.format != null) {inherit (secret) format;}
          // lib.optionalAttrs (secret.path != null) {inherit (secret) path;})
        sopsSources
        // lib.concatMapAttrs (_: i: i.sops or {}) issuers;
    }))

    # A deployment reloads or restarts these services itself, and waits for
    # them, when what a secret they use is made from changes. It does so once
    # the system has installed and generated the secrets. A deployment does
    # not know of a change to a file that an application keeps, or to one
    # that the machine has only a reference to.
    {
      systemd.services = lib.mkMerge (
        map (entry: {
          ${entry.service} = {config, ...}: {
            # For a unit reloaded on every change, the normal trigger
            # already selects a reload. Reserve reloadTriggers for others.
            restartTriggers = lib.mkIf config.reloadIfChanged (made entry);
            reloadTriggers = lib.mkIf (!config.reloadIfChanged) (made entry);
          };
        }) (deployed config.idr.secrets-reloads)
        ++ lib.mapAttrsToList (service: triggers: {${service}.restartTriggers = triggers;}) config.idr.secrets-restart-triggers
      );
    }
  ];
}
