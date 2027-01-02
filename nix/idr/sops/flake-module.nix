top: args @ {
  lib,
  config,
  self,
  inputs,
  flake-parts-lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) lab;
  scripts = ../../scripts;
in {
  options.idr = {
    roleDirs = lib.mkOption {
      description = ''
        List of directories relative to the project root.
        Used to generate .sops.yaml for roles from the specified directories.
        A subdirectory is a role when `idr.meta.roles` has its name.
      '';
      type = lib.types.listOf lib.types.str;
      default = [];
      defaultText = lib.literalExpression ''["nix/role"]'';
    };
    machineDirs = lib.mkOption {
      description = ''
        List of directories relative to the project root.
        Used to generate .sops.yaml for machines from the specified directories.
      '';
      type = lib.types.listOf lib.types.str;
      default = [];
      defaultText = lib.literalExpression ''["nix/machine"]'';
    };
    sops = {
      stores = {
        json = {
          indent = lib.mkOption {
            description = ''
              Number of spaces for indentation in JSON output.
            '';
            type = lib.types.int;
            default = 2;
          };
        };
        json_binary = {
          indent = lib.mkOption {
            description = ''
              Number of spaces for indentation in JSON binary output.
            '';
            type = lib.types.int;
            default = 2;
          };
        };
        yaml = {
          indent = lib.mkOption {
            description = ''
              Number of spaces for indentation in YAML output.
            '';
            type = lib.types.int;
            default = 2;
          };
        };
      };
      creation_rules = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              priority = lib.mkOption {
                type = lib.types.int;
                default = 0;
                description = "Priority for ordering rules. Higher comes first.";
              };
              rule = lib.mkOption {
                type = lib.types.attrsOf lib.types.unspecified;
                description = "A single SOPS creation rule, using raw attributes.";
              };
            };
          }
        );

        default = [];
        description = "List of SOPS creation rules with priority and raw rule attributes.";
      };
    };
  };

  options.perSystem = flake-parts-lib.mkPerSystemOption ({
    config,
    system,
    pkgs,
    ...
  }: let
    # Reuse this evaluation (including input overrides). Keep project paths
    # relative so scripts read the working tree's current secrets.
    machineSecrets = lib.mapAttrs (_: machine: let
      file = machine.config.idr.preset.base.defaultSopsFile or null;
      projectPrefix = "${self}/";
    in
      if file == null
      then null
      else if lib.hasPrefix projectPrefix (toString file)
      then builtins.unsafeDiscardStringContext (lib.removePrefix projectPrefix (toString file))
      else toString file)
    (self.nixosConfigurations or {});
    needsLanKey = name: file: let
      lan = self.nixosConfigurations.${name}.config.idr.connectivity.lan or {advertise = false;};
    in
      file != null && !(lib.hasPrefix "/" file) && lan.advertise && lan.publicKey == null;
    lanKeyFiles = lib.unique (lib.attrValues (lib.filterAttrs needsLanKey machineSecrets));
  in {
    devshells.default = {
      devshell.startup.idr-sops-write-rotation-metadata = {
        deps = ["idr-write-files"];
        text = ''
          idr-with-project-lock ${pkgs.writeShellScript "idr-write-rotation-metadata" ''
            set -e
            nu -n --no-std-lib --no-history ${scripts}/idr-sops-updatekeys.nu --pending
            ${lib.optionalString (lanKeyFiles != []) ''
              PATH=${lib.makeBinPath [pkgs.openssl]}:$PATH nu -n --no-std-lib --no-history ${scripts}/idr-sops-write-lan-keys.nu ${lib.escapeShellArgs lanKeyFiles}
            ''}
            nu -n --no-std-lib --no-history ${scripts}/idr-write-last-changed-files-metadata.nu
            nu -n --no-std-lib --no-history ${scripts}/idr-sops-write-rotation-metadata.nu
          ''}
        '';
      };
      devshell.startup.idr-sops-clean-host-keys = {
        deps = ["idr-write-files"];
        text = let
          machineSecretsFile = pkgs.writeText "idr-machine-secrets.json" (builtins.toJSON machineSecrets);
        in ''
          nu -n --no-std-lib --no-history ${scripts}/idr-sops-clean-host-keys.nu ${machineSecretsFile}
        '';
      };
    };

    # The lab flavour's policy goes to a file of its own, which idr-with-lab writes.
    idr.files.".sops.yaml" = lib.mkIf (!lab.enable && builtins.length args.config.idr.sops.creation_rules > 0) {
      copy = true;
      content = pkgs.writers.writeYAML ".sops.yaml" args.config.flake.idr.sops;
      postWrite = ''
        nu -n --no-std-lib --no-history ${scripts}/idr-sops-updatekeys.nu
      '';
    };
  });

  config = {
    # The project's SOPS policy as written to .sops.yaml, or null without
    # creation rules. Machines and idr-rotate-keys read it without building a file.
    flake.idr.sops =
      if config.idr.sops.creation_rules == []
      then null
      else
        config.idr.sops
        // {
          creation_rules =
            builtins.map
            (item:
              assert lib.assertMsg (lab.enable || (item.rule.path_regex or "") == "\\.lab\\.(json|yaml|bin)$" || !(lib.hasInfix lab.age.recipient (builtins.toJSON item.rule)))
              "A SOPS creation rule names the public age key of lab files, which everyone can decrypt with: ${lab.age.recipient}. Remove it from the team and from idr.sops.creation_rules.";
                item.rule)
            (lib.sort (a: b: a.priority > b.priority) config.idr.sops.creation_rules);
        };

    idr.roleDirs = ["nix/role"];
    idr.machineDirs = ["nix/machine"];
    idr.sops.creation_rules = let
      # Anyone can decrypt a lab file: one public key takes the place of
      # every person. A machine that is a member has a lab key of its own.
      members = group: let
        inGroup = lib.filter (member: builtins.elem group (member.groups or [])) (lib.attrValues top.self.lib.team);
      in
        if lab.enable
        then [lab.age.recipient] ++ lib.concatMap (member: lib.optional (member ? lab.agePublicKey) member.lab.agePublicKey) inGroup
        else lib.concatMap (member: lib.optional (member ? agePublicKey) member.agePublicKey) inGroup;
      labFirst = 1000000;
      own = priority:
        if lab.enable
        then labFirst + priority
        else priority;
      machineRecipient = machine: let
        name = machine.config.networking.hostName or "<unnamed>";
        file = machine.config.idr.preset.base.defaultSopsFile or null;
        secrets = lib.optionalAttrs (file != null && lib.hasSuffix ".json" file) (lib.importJSON file);
      in
        secrets.ssh_host_ed25519_key_age_pub_unencrypted
        or (throw "SOPS recipient machine ${name} must have ssh_host_ed25519_key_age_pub_unencrypted in its idr.preset.base.defaultSopsFile.");
      subDirectories = dirs:
        lib.concatMap
        (dir:
          lib.optionals
          (builtins.pathExists "${self}/${dir}")
          (lib.mapAttrsToList
            (name: _: "${dir}/${name}")
            (lib.filterAttrs (_: type: type == "directory") (builtins.readDir "${self}/${dir}"))))
        dirs;
      machines =
        lib.flatten
        (builtins.map
          (
            machineDir: let
              hostName = builtins.baseNameOf machineDir;
              prefix = lib.escape ["/" "-"] (lib.escapeRegex machineDir);
              hasConfig =
                self.nixosConfigurations ? ${hostName}.config.idr.preset.base.enable
                && self.nixosConfigurations.${hostName}.config.idr.preset.base.enable;
              cfg = lib.optionalAttrs hasConfig self.nixosConfigurations.${hostName}.config;
              id = cfg.idr.preset.base.id;
              sops =
                lib.optionalAttrs
                (cfg.idr.preset.base.defaultSopsFile != null && lib.hasSuffix ".json" cfg.idr.preset.base.defaultSopsFile)
                (builtins.fromJSON (builtins.readFile cfg.idr.preset.base.defaultSopsFile));
              recipients = members "host-${hostName}-${id}";
            in
              lib.optional hasConfig {
                recipients = lib.unique (
                  recipients
                  ++ map machineRecipient (cfg.idr.preset.base.sopsRecipientMachines or [])
                  ++ (
                    lib.optional
                    (sops ? ssh_host_ed25519_key_age_pub_unencrypted)
                    sops.ssh_host_ed25519_key_age_pub_unencrypted
                  )
                );
                path_regex = "^${prefix}\\/.*\\.${lab.infix}\\.(json|yaml|bin)$";
                diskKeyPathRegex = "^${prefix}\\/disk-key\\.${lab.infix}\\.json$";
                dir = machineDir;
                roles =
                  lib.optionals
                  (cfg.idr ? roles)
                  (builtins.attrNames
                    (lib.filterAttrs (name: role: role.enable) cfg.idr.roles));
                name = hostName;
              }
          )
          (subDirectories config.idr.machineDirs));
      unlockServerRecipients = members "unlock-server";
      roles =
        lib.flatten
        (builtins.map
          (
            roleDir: let
              roleName = builtins.baseNameOf roleDir;
              prefix = lib.escape ["/" "-"] (lib.escapeRegex roleDir);
              meta = config.idr.meta.roles.${roleName} or null;
              recipients = members "role-${meta.name}";
              relatedMachines = builtins.filter (machine: builtins.elem meta.name machine.roles) machines;
            in
              lib.optional (meta != null) {
                recipients =
                  lib.unique
                  (recipients ++ (lib.flatten (builtins.map (machine: machine.recipients) relatedMachines)));
                path_regex = "^${prefix}\\/.*\\.${lab.infix}\\.(json|yaml|bin)$";
                name = roleName;
                dir = roleDir;
              }
          )
          (subDirectories config.idr.roleDirs));
      # Project files by their path below the project root, others as null.
      projectFile = file: let
        path = toString file;
      in
        if lib.hasPrefix "${self}/" path
        then lib.removePrefix "${self}/" path
        else null;
      defaultFiles = lib.concatMap (machine:
        map projectFile (
          lib.optional ((machine.config.idr.preset.base.defaultSopsFile or null) != null) machine.config.idr.preset.base.defaultSopsFile
          ++ lib.optional (machine.options.sops.defaultSopsFile.isDefined or false) machine.config.sops.defaultSopsFile
        ))
      (lib.attrValues (self.nixosConfigurations or {}));
      # A machine that reads a SOPS file of another machine or role directory
      # also becomes a recipient of that file, as do the machines of other
      # projects that its source lists, also for a file that the machine only
      # names for others, such as for its gateway. The file keeps the
      # recipients of its directory. Files outside the project, or outside
      # machine and role directories, follow their own rules. Those rules
      # name people, whom a lab file does not have: it follows its readers.
      shared = reader: recipient: source: let
        file = projectFile source.file;
        directory = lib.findFirst (entry: lib.hasPrefix "${entry.dir}/" file) null (machines ++ roles);
        owner =
          if directory == null && lab.enable
          then {recipients = [lab.age.recipient];}
          else directory;
        added =
          lib.optional (source.reader && recipient != null && !(builtins.elem recipient owner.recipients)) recipient
          ++ map machineRecipient source.recipientMachines;
      in
        lib.optional (file != null && owner != null && added != []) (
          # The added recipients can decrypt the whole file.
          if directory != null && builtins.elem file defaultFiles
          then throw "${file} is the default SOPS file of a machine, but ${reader} shares it with other machines, which could then decrypt all of it. Keep secrets shared with other machines in a file of their own."
          else {
            inherit file;
            recipients = owner.recipients ++ added;
          }
        );
      sharedFiles =
        lib.concatMap (reader: let
          machine = self.nixosConfigurations.${reader.name};
          defaultFile = machine.config.idr.preset.base.defaultSopsFile or null;
          # A machine without a key yet, such as one not installed, gets none.
          recipient =
            (lib.optionalAttrs (defaultFile != null && lib.hasSuffix ".json" (toString defaultFile)) (lib.importJSON defaultFile))
            .ssh_host_ed25519_key_age_pub_unencrypted
            or null;
        in
          lib.concatMap (shared "a secret of ${reader.name}" recipient) (machine.config.idr.secrets-sops-files or []))
        machines
        # Even an issuer without local consumers can name a recipient
        # in a different project. Public projections have no SOPS file.
        ++ lib.concatMap (entry:
          shared "a project secret" null (entry // {reader = false;}))
        (top.idr-lib.secretSopsFiles (lib.attrValues (config.idr.secrets or {})));
    in
      # Plain sops can make a lab file. The machines that read it become
      # recipients when the lab files are brought up to date. A rule of the
      # project's own may match a lab file too and names people: in either
      # flavour a lab file follows the rules here alone, this one last.
      [
        {
          priority = labFirst - 1;
          rule = {
            path_regex = "\\.lab\\.(json|yaml|bin)$";
            age = [lab.age.recipient];
          };
        }
      ]
      ++ lib.mapAttrsToList (file: entries: {
        priority = own 1;
        rule = {
          path_regex = "^${lib.escape ["/" "-"] (lib.escapeRegex file)}$";
          age = lib.unique (lib.concatMap (entry: entry.recipients) entries);
        };
      }) (lib.groupBy (entry: entry.file) sharedFiles)
      ++ (map (machine: {
          priority = own 1;
          rule = {
            path_regex = machine.diskKeyPathRegex;
            age = lib.unique (machine.recipients ++ unlockServerRecipients);
          };
        })
        machines)
      ++ builtins.map ({
        recipients,
        path_regex,
        ...
      }: {
        priority = own 0;
        rule = {
          inherit path_regex;
          age = recipients;
        };
      })
      (machines ++ roles);
  };
}
