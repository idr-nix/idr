top: args @ {
  lib,
  config,
  self,
  inputs,
  extendModules,
  ...
}: let
  inherit (top.idr-lib.lab) sibling;
  lab = args.idr-lab or false;
  scripts = ../../scripts;
  # The public halves of secrets are read from SOPS files during evaluation,
  # and machines read one another's configuration, so the lab flavour is an
  # evaluation of the whole flake, in which every input that has a lab
  # flavour is replaced by it too.
  variant = extendModules {
    specialArgs = {
      idr-lab = true;
      self = labSelf;
      inputs = labInputs;
    };
  };
  labSelf = self // variant.config.flake // {inputs = labInputs;};
  labInputs =
    lib.mapAttrs (
      name: input:
        if name == "self"
        then labSelf
        else if input ? idr.lab
        then input // input.idr.lab
        else input
    )
    inputs;
  projectFile = file: let
    path = toString file;
  in
    if lib.hasPrefix "${self}/" path
    then builtins.unsafeDiscardStringContext (lib.removePrefix "${self}/" path)
    else null;
  # The lab files of each machine of this project: those that hold its keys,
  # and the fields that it reads from SOPS files, which its lab machine reads
  # from their lab files. A lab machine that is configured differently can
  # read others; this list only tells when to look.
  labFile = file: lib.mapNullable projectFile (lib.mapNullable sibling file);
  field = sopsFile: key: let
    file = labFile sopsFile;
  in
    lib.optional (file != null && key != "" && lib.any (extension: lib.hasSuffix extension file) [".json" ".yaml"]) {
      inherit file;
      # sops-nix descends into nested values along a path.
      key = lib.head (lib.splitString "/" key);
    };
  machines = lib.concatLists (lib.mapAttrsToList (name: machine: let
    base = machine.config.idr.preset.base or {};
    secrets = labFile (base.defaultSopsFile or null);
    disk = base.preFormatFiles."/disk-key.txt" or null;
    diskFile = labFile (disk.sopsFile or null);
  in
    lib.optional (secrets != null && lib.hasSuffix ".json" secrets) {
      inherit name secrets;
      diskKey =
        if diskFile != null && disk.key != null
        then {
          file = diskFile;
          inherit (disk) key;
        }
        else null;
      fields = lib.unique (lib.concatMap (secret: lib.optionals (lib.elem secret.format ["json" "yaml"]) (field secret.sopsFile secret.key)) (lib.attrValues (machine.config.sops.secrets or {}))
        # The machine reads this key only once it has one, and the shell
        # creates both in one run.
        ++ lib.optional (machine.config.idr.connectivity.lan.advertise or false) {
          file = secrets;
          key = "lan_discovery_ed25519_key";
        });
    })
  (self.nixosConfigurations or {}));
  inventory = {
    inherit machines;
    root = {
      certificate = "${top.idr-lib.lab.files.rootCertificate}";
      key = "${top.idr-lib.lab.files.rootKey}";
    };
    # A declaration of the project's own may have its readers in other
    # projects only.
    fields = lib.unique (lib.concatMap (secret: let
      source = secret.source or {};
    in
      lib.optionals ((source.sopsFile or null) != null && (source.key or null) != null) (field source.sopsFile source.key))
    (lib.attrValues (config.idr.secrets or {})));
  };
in {
  config = {
    flake.idr = lib.optionalAttrs (!lab) {lab = variant.config.flake;};

    perSystem = {
      config,
      pkgs,
      system,
      ...
    }: let
      shell = config.devshells.default;
      idr-with-lab =
        pkgs.writers.writeNuBin "idr-with-lab" {
          makeWrapperArgs = [
            "--prefix"
            "PATH"
            ":"
            (lib.makeBinPath [pkgs.bash pkgs.coreutils pkgs.flock pkgs.gitMinimal pkgs.nix pkgs.sops pkgs.ssh-to-age pkgs.mkpasswd])
            "--add-flags"
            (pkgs.writers.writeJSON "idr-lab-inventory.json" inventory)
          ];
        } ''
          source ${scripts}/idr-with-lab.nu
        '';
    in
      if lab
      then {
        devshells.default.env = [
          {
            name = "IDR_LAB";
            value = "1";
          }
        ];
        # What idr-with-lab runs a command with.
        legacyPackages.idrEnvironment = pkgs.writers.writeJSON "idr-lab-environment.json" {
          # The commands whose lab flavour has data of its own built in. The
          # whole shell would evaluate every package of the flavour.
          bin = "${pkgs.buildEnv {
            name = "idr-lab-tools";
            paths = map (command: command.package) (lib.filter (command: lib.elem command.name ["idr-rotate-keys" "idr-update-certs"]) shell.commands);
          }}/bin";
          env =
            lib.listToAttrs (map (variable: lib.nameValuePair variable.name (toString variable.value))
              (lib.filter (variable: variable.value != null) shell.env));
          policy =
            if args.config.flake.idr.sops == null
            then null
            else pkgs.writers.writeYAML "sops.lab.yaml" args.config.flake.idr.sops;
          updateKeys = ["nu" "-n" "--no-std-lib" "--no-history" "${scripts}/idr-sops-updatekeys.nu"];
          # The shell's own steps that keep SOPS files current, here for lab files.
          maintain = lib.concatMap (name: lib.optional (shell.devshell.startup ? ${name}) shell.devshell.startup.${name}.text) [
            "idr-sops-write-rotation-metadata"
            "idr-generate-secrets"
          ];
        };
      }
      else {
        legacyPackages.idr.lab = labSelf.legacyPackages.${system} // labSelf.packages.${system};
        devshells.default = {
          packages = [idr-with-lab];
          # Lab files follow the project's own without an evaluation of the
          # lab flavour at every start, and a failure leaves the shell usable.
          devshell.startup.idr-lab = {
            deps = ["idr-sops-write-rotation-metadata"];
            text = ''
              if [ -w "$PRJ_ROOT" ] && [ -z "''${CI:-}" ]; then
                ${lib.getExe idr-with-lab} --if-behind || true
              fi
            '';
          };
        };
      };
  };
}
