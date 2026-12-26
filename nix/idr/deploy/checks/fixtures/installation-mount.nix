{pkgs}: let
  operation = name: ''
    "${name}\n" | save --append $env.OPERATIONS
    if (open --raw /dev/stdin | is-not-empty) {
      "input\n" | save --append $env.OPERATIONS
    }
    exit ($env | get --optional ${name}_STATUS | default "0" | into int)
  '';
  record = name: pkgs.writers.writeNu name (operation name);
  meta = {
    system = pkgs.stdenv.hostPlatform.system;
    nixSettings = {};
    disko.disks.root.path = "/dev/installation-test";
    mountScript = record "mount";
    mountScriptNoDeps = record "mountNoDeps";
    formatMount = pkgs.writers.writeNuBin "disko-format-mount" (operation "format");
    formatMountNoDeps = pkgs.writers.writeNuBin "disko-format-mount" (operation "formatNoDeps");
    diskoScript = record "wipe";
    diskoScriptNoDeps = record "wipeNoDeps";
  };
  evaluateWith = metadata: arguments:
    import ../../../../scripts/idr-anywhere.nix ({
        expectedDisks = ["/dev/installation-test"];
        projectRoot = "/unused";
        node = "test-machine";
        flake = {
          inputs.nixpkgs = {
            inherit (pkgs) lib;
            legacyPackages.${pkgs.stdenv.hostPlatform.system} = pkgs;
          };
          deploy.nodes.test-machine.profiles.system.path.idr.meta = metadata;
        };
      }
      // arguments);
  evaluate = evaluateWith meta;
  prompted = evaluateWith (pkgs.lib.recursiveUpdate meta {disko.passwordPrompts = ["root"];});
  unattendedPrompt = diskoMode:
    (prompted {
      inherit diskoMode;
      nonInteractive = true;
    }).system.build;
  mounting = (evaluate {diskoMode = "mount";}).system.build;
  formatting = (evaluate {}).system.build;
  unattended = (evaluate {nonInteractive = true;}).system.build;
  wiping =
    (evaluate {
      diskoMode = "wipe";
      nonInteractive = true;
    }).system.build;
  scripts = pkgs.writeText "installation-mount-scripts.json" (builtins.toJSON {
    inherit (mounting) mountScript mountScriptNoDeps;
    inherit (formatting) diskoScript;
    unattended = unattended.diskoScript;
    unattendedNoDeps = unattended.diskoScriptNoDeps;
    wipe = wiping.diskoScript;
    wipeNoDeps = wiping.diskoScriptNoDeps;
  });
in
  assert !(mounting ? diskoScript);
  assert !(formatting ? mountScript);
  assert !(wiping ? mountScript);
  assert !(builtins.tryEval (unattendedPrompt "disko").diskoScript).success;
  assert !(builtins.tryEval (unattendedPrompt "wipe").diskoScriptNoDeps).success;
  assert (unattendedPrompt "mount").mountScript == mounting.mountScript;
  assert (prompted {}).system.build.diskoScript == formatting.diskoScript;
    pkgs.runCommand "installation-mount" {
      nativeBuildInputs = with pkgs; [coreutils nushell];
      SCRIPT_SOURCE = ../../../../scripts;
      SCRIPT_PATHS = scripts;
    } ''
      nu --no-config-file --no-std-lib --no-history ${./installation-mount.nu}
      touch "$out"
    ''
