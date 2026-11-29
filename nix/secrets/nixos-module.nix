top: moduleArgs @ {
  inputs,
  config,
  pkgs,
  lib,
  options,
  ...
}: let
  inherit (top.idr-lib) isSecret;
  secrets-source = config.idr.secrets-source;
  isSopsSecret = source: source.sopsFile != null;
  # A secret's group, as systemd-sysusers allows: of letters, digits, `_` and
  # `-`, within 31 characters. Another name is shortened, with the rest
  # written as `_`, and keeps a hash of the whole.
  groupOf = name: let
    group = "keys_${name}";
    allowed = character: builtins.match "[A-Za-z0-9_-]" character != null;
    shortened = lib.concatMapStrings (character:
      if allowed character
      then character
      else "_") (lib.stringToCharacters (builtins.substring 0 17 name));
  in
    if lib.stringLength group <= 31 && lib.all allowed (lib.stringToCharacters name)
    then group
    else "keys_${shortened}-${top.idr-lib.shortHash 8 name}";
  # Inputs of generated sources that are no shell variable names, which the
  # generator's environment would refuse, printing their values, or that
  # would replace its $out or set Bash itself.
  invalidInputs = lib.concatLists (lib.mapAttrsToList (name: source:
    lib.optionals (!(isSopsSecret source))
    (map (variable: "${name}.secrets.${variable}")
      (lib.filter (variable: builtins.match "[A-Za-z_][A-Za-z0-9_]*" variable == null || variable == "out" || lib.hasPrefix "BASH" variable) (lib.attrNames source.secrets))))
  sources);
  # Sources by their reload target.
  byTarget = lib.listToAttrs (lib.mapAttrsToList (name: source: lib.nameValuePair (reference name source).reloadTarget name) sources);
  # What a secret is made from: its SOPS file's content with the key and
  # format read from it, or its generator and what each input is made from.
  madeFrom = name: let
    source = sources.${name};
  in
    builtins.toJSON (
      if isSopsSecret source
      then {
        file =
          if lib.isPath source.sopsFile
          then builtins.hashFile "sha256" source.sopsFile
          else toString source.sopsFile;
        inherit (source) key;
        # As sops-nix reads it, also when it comes from the default.
        format = config.sops.secrets.${name}.format or source.format;
      }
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
  # Groups that several sources would share.
  sharedGroups = lib.filterAttrs (_: names: lib.length names > 1) (lib.groupBy groupOf (lib.attrNames sources));
  # A source's reference follows from its name alone.
  reference = name: source: {
    path =
      if isSopsSecret source
      then config.sops.secrets.${name}.path
      else "/run/idr-secrets/${name}";
    group = groupOf name;
    reloadTarget = "op-key-${name}-reload.target";
    restartTarget = "op-key-${name}-restart.target";
  };
  resolve = name: value:
    if isSecret value
    then value
    else reference name value;
  # The sources to provide, including those nested in a generated secret's
  # inputs, which are named after their parent and variable. A reference is an
  # alias and provides nothing. A reference may itself be read from
  # idr.secrets, so the keys of idr.secrets-source and idr.secrets must not
  # depend on telling references from sources: both are lazy attribute sets,
  # and idr.secrets lists only the top-level names.
  flatten = prefix: values:
    lib.concatLists (lib.mapAttrsToList (name: value: let
      full = prefix + name;
    in
      lib.optionals (!isSecret value) (
        [(lib.nameValuePair full (value // {secrets = lib.mapAttrs (variable: resolve "${full}-${variable}") value.secrets;}))]
        # A source read from SOPS uses no inputs.
        ++ lib.optionals (value.sopsFile == null) (flatten "${full}-" value.secrets)
      ))
    values);
  flattened = flatten "" secrets-source;
  sources = lib.listToAttrs flattened;
  sopsSources = lib.filterAttrs (_: isSopsSecret) sources;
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
      else environmentFile (builtins.attrNames template.secrets)
    );
  # Without exec or template, the inputs become a systemd EnvironmentFile.
  environmentFile = names: ''
    ${pkgs.jq}/bin/jq -rn \
      '$ARGS.positional[] as $name
        | $name + "=\"" + (
            $ENV[$name]
            | split("\\") | join("\\\\")
            | split("\"") | join("\\\"")
          ) + "\""' \
      --args ${lib.escapeShellArgs names}
  '';
in {
  key = toString ./nixos-module.nix;

  imports = [(lib.modules.importApply ./services.nix top)];

  options.idr = {
    secrets-source = lib.mkOption {
      description = ''
        Declarative secret sources specifying how each secret is derived from SOPS or exec scripts.
        A secret reference makes the name an alias of that secret.
      '';
      type = lib.types.lazyAttrsOf top.idr-lib.types.localSecretOrSource;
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
    secrets = lib.mkOption {
      description = ''
        Resolved secrets generated from idr.secrets-source, providing paths and access control metadata.
      '';
      type = lib.types.lazyAttrsOf top.idr-lib.types.secret;
      default = {};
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
      defaultText = "The SOPS files of idr.secrets-source, including nested sources, and of idr.secrets-recipients.";
    };
    secrets-recipients = lib.mkOption {
      description = ''
        SOPS files that other machines read, such as a gateway's, each with the
        machines of other projects its source names as recipients. This
        machine does not read them.
      '';
      internal = true;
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
      internal = true;
      type = lib.types.listOf lib.types.raw;
      default = [];
    };
  };
  config = lib.mkMerge [
    {
      idr.secrets = lib.mapAttrs resolve secrets-source;

      systemd.tmpfiles.rules = lib.optional (sources == {}) "R /run/idr-secrets - - - -";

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
          message = "Generated idr.secrets-source names must not be .out, .secret, .ignore, or .input-hashes.";
        }
        {
          assertion = lib.allUnique (map (entry: entry.name) flattened);
          message = "idr.secrets-source: a nested source is named <parent>-<variable>, which must not be the name of another source.";
        }
        {
          assertion = invalidInputs == [];
          message = "idr.secrets-source: inputs are environment variables, so their names must be letters, digits and _, not starting with a digit, and neither out nor BASH...: ${lib.concatStringsSep ", " invalidInputs}";
        }
        {
          assertion = sharedGroups == {};
          message = "idr.secrets-source: these sources would share a group, so rename one of each: ${lib.concatStringsSep "; " (lib.mapAttrsToList (group: names: "${lib.concatStringsSep ", " names} (${group})") sharedGroups)}";
        }
      ];
    }

    (lib.mkIf (sources != {}) (lib.optionalAttrs (options ? sops) {
      users.groups =
        (lib.concatMapAttrs
          (name: secret: {
            ${groupOf name} = {};
          })
          sources)
        // {
          keys = {};
        };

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

      systemd.services.idr-secrets = let
        templateSecrets = lib.filterAttrs (name: secret: !(isSopsSecret secret)) sources;
        templateNames = builtins.attrNames templateSecrets;
        isDependency = producer: consumer:
          lib.any
          (secret: toString secret.path == toString (reference producer templateSecrets.${producer}).path)
          (builtins.attrValues templateSecrets.${consumer}.secrets);
        templateOrder = lib.toposort isDependency templateNames;
        orderedTemplateNames =
          if lib.any (name: isDependency name name) templateNames || templateOrder ? cycle
          then throw "idr.secrets-source contains a dependency cycle"
          else templateOrder.result;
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
        # The secrets' groups exist only once the system has created them.
        after = requires ++ ["systemd-sysusers.service" "userborn.service"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          RuntimeDirectory = "idr-secrets";
          RuntimeDirectoryMode = "0751";
          RuntimeDirectoryPreserve = true;
          UMask = "0077";
          Group = config.users.groups.keys.name;
        };
        unitConfig = {
          DefaultDependencies = "no";
          ReloadPropagatedFrom = lib.mapAttrsToList (name: _: "op-key-${name}-reload.target") sources;
        };
        path = with pkgs; [gettext bash ripgrep findutils diffutils coreutils];
        restartIfChanged = true;
        script = ''
          set -euo pipefail
          trap 'rm -rf "$RUNTIME_DIRECTORY/.out" "$RUNTIME_DIRECTORY/.secret"' EXIT
          rm -rf "$RUNTIME_DIRECTORY/.out" "$RUNTIME_DIRECTORY/.secret"
          mkdir -p "$RUNTIME_DIRECTORY/.input-hashes"
          rm -f "$RUNTIME_DIRECTORY/.ignore" "$RUNTIME_DIRECTORY/.input-hashes/.ignore"
          touch "$RUNTIME_DIRECTORY/.ignore" "$RUNTIME_DIRECTORY/.input-hashes/.ignore"

          ${lib.concatStringsSep "\n" (map (templateName: let
              template = templateSecrets.${templateName};
              group = config.users.groups.${groupOf templateName}.name;
              mkSecret = generator template;
            in ''
              echo "/${templateName}" >> "$RUNTIME_DIRECTORY/.ignore"
              echo "/${templateName}" >> "$RUNTIME_DIRECTORY/.input-hashes/.ignore"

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
            '')
            orderedTemplateNames)}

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
        notified = lib.filterAttrs (_: source: !(isSopsSecret source) || config.sops.useSystemdActivation) sources;
      in {
        after = ["idr-secrets.service"];
        path = [pkgs.coreutils];
        serviceConfig = {
          Type = "oneshot";
          RuntimeDirectory = "idr-secrets-notify";
          RuntimeDirectoryMode = "0700";
          RuntimeDirectoryPreserve = true;
          UMask = "0077";
        };
        # Each secret's record, of its hash and its generator, changes as one
        # and only once systemd has the jobs, so that a failed run is repeated.
        script = ''
          set -euo pipefail
          restart_targets=()
          reload_targets=()
          records=()
          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: source: let
              file = (reference name source).path;
              # Changed inputs reach a generated secret's consumers through
              # their own targets, which these follow; only a changed
              # generator, or inputs bound anew, need notifying here.
              generated = !(isSopsSecret source);
              identity = builtins.toJSON {
                generator = toString (generator source);
                inputs = lib.mapAttrs (_: input: toString input.path) source.secrets;
              };
            in ''
              if [[ -f ${lib.escapeShellArg file} ]]; then
                inputs_hash=$(sha256sum < ${lib.escapeShellArg file})
                previous_inputs_hash=""
                previous_identity=""
                record="$RUNTIME_DIRECTORY/"${lib.escapeShellArg "${name}.record"}
                if [[ -f "$record" ]]; then
                  { IFS= read -r previous_inputs_hash || true; IFS= read -r previous_identity || true; } < "$record"
                fi
                identity=${lib.escapeShellArg (lib.optionalString generated identity)}
                records+=("$record" "$inputs_hash" "$identity")
                changed=${
                if generated
                then ""
                else "1"
              }
                if [[ "$previous_identity" != "$identity" ]]; then
                  changed=1
                fi
                if [[ -n "$changed" && -n "$previous_inputs_hash" && "$previous_inputs_hash" != "$inputs_hash" ]]; then
                  restart_targets+=(${lib.escapeShellArg "op-key-${name}-restart.target"})
                  reload_targets+=(${lib.escapeShellArg "op-key-${name}-reload.target"})
                fi
              fi
            '')
            notified)}

          if [[ ''${#restart_targets[@]} -gt 0 ]]; then
            ${config.systemd.package}/bin/systemctl --no-block try-restart "''${restart_targets[@]}"
            ${config.systemd.package}/bin/systemctl --no-block try-reload-or-restart "''${reload_targets[@]}"
          fi
          for ((i = 0; i < ''${#records[@]}; i += 3)); do
            printf '%s\n%s\n' "''${records[i + 1]}" "''${records[i + 2]}" > "''${records[i]}.new"
            mv -f "''${records[i]}.new" "''${records[i]}"
          done
        '';
      };

      sops.secrets =
        lib.mapAttrs
        (name: secret:
          {
            inherit (secret) sopsFile key;
            group = config.users.groups.${groupOf name}.name;
            mode = "0440";
            reloadUnits = secret.reloadUnits ++ lib.optional (!config.sops.useSystemdActivation) "op-key-${name}-reload.target";
            restartUnits = secret.restartUnits ++ lib.optional (!config.sops.useSystemdActivation) "op-key-${name}-restart.target";
          }
          // lib.optionalAttrs (secret.format != null) {inherit (secret) format;}
          // lib.optionalAttrs (secret.path != null) {inherit (secret) path;})
        sopsSources;
    }))

    # A deployment reloads these services itself, and waits for them, when
    # what a secret they use is made from changes. It does so once the system
    # has installed and generated the secrets.
    (lib.mkIf (sources != {}) {
      systemd.services = lib.mkMerge (map (entry:
        lib.optionalAttrs (byTarget ? ${entry.target}) {
          ${entry.service}.reloadTriggers = [(madeFrom byTarget.${entry.target})];
        })
      config.idr.secrets-reloads);
    })
  ];
}
