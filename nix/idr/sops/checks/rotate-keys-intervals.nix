top: {lib, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: let
    project = config.checks.mk-project;
    snapshot = pkgs.writeText "rotation-interval-observations.py" ''
      import hashlib
      import json
      import subprocess
      import sys

      result = {}
      for filename, fields in {
          "secrets": ["ssh_host_ed25519_key", "initrd_ssh_host_ed25519_key", "root_password"],
          "disk-key": ["disk_key"],
      }.items():
          path = "nix/machine/test-machine/" + filename + "." + sys.argv[1] + ".json"
          secrets = json.loads(subprocess.check_output(["sops", "decrypt", path]))
          for field in fields:
              annotation = dict(part.split("=", 1) for part in secrets[field + "@_unencrypted"].split())
              result[field] = {
                  "hash": hashlib.sha256(secrets[field].encode()).hexdigest(),
                  **annotation,
              }
      print(json.dumps(result))
    '';
    # A key whose public half names another secret, as the connection of an
    # etcd client is named by its member's key.
    named = dependent:
      pkgs.writeText "named-by-key.nix" ''
        top: {...}: let
          pair = top.idr-lib.secretFrom "pair" {
            sopsFile = ../pair.enc.json;
            key = "private";
            format = "json";
            generate.wireguard = {};
            rotate = null;
          };
        in {
          idr.secrets-used = [pair];
          ${lib.optionalString dependent ''
          idr.secrets."named-''${builtins.substring 0 8 (builtins.hashString "sha256" pair.publicKey)}" = {
            sopsFile = ../pair.enc.json;
            key = "named";
            format = "json";
            generate.random = {};
          };
        ''}
        }
      '';
  in {
    checks.rotate-keys-intervals = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (pkgs.stdenv.hostPlatform) isLinux;
      inherit (config.node.pkgs.stdenv.hostPlatform) system;
      machineId = top.self.nixosConfigurations."example-${system}".config.idr.preset.base.id;
    in {
      imports =
        (with top.self.modules.nixosTest; [base operator ssh-git])
        ++ [
          (lib.modules.importApply ../../../testing/fixtures/operator-project.nix {inherit project machineId;})
        ];

      name = "rotate-keys-intervals";
      globalTimeout = 25 * 60;
      idr.test.storePaths = [top.self.packages.${system}.default];
      defaults = {pkgs, ...}: {
        environment.systemPackages = [pkgs.python3 pkgs.wireguard-tools];
      };
      containers = lib.optionalAttrs isLinux {machine = {};};
      nodes = lib.optionalAttrs (!isLinux) {
        machine = {
          virtualisation = {
            memorySize = 8192;
            cores = 8;
          };
          networking.useDHCP = false;
        };
      };

      testScript = ''
        import json
        import shlex

        def operator(command):
            return machine.succeed(
                "su - operator -c " + shlex.quote("cd project && " + command),
                timeout=900,
            )

        start_all()
        machine.wait_for_unit("sshd.service")
        operator("nix flake update team")
        operator("direnv allow")

        with subtest("edit an interval through SOPS and rotate only the expired field"):
            # These edits and snapshots form one interval operation: reloading startup between them
            # would rotate the zero-interval key before the explicit command under test.
            operator(
                "direnv exec . bash -euo pipefail <<'COMMANDS'\n"
                # The archived example's timestamps can already be older than its default interval.
                # Removing one annotation also checks the unconfigured default for a newly written one.
                "sops unset nix/machine/test-machine/secrets.enc.json '[\"initrd_ssh_host_ed25519_key@_unencrypted\"]'\n"
                "idr-rotate-keys --force test-machine\n"
                "python ${snapshot} enc > /tmp/interval-before.json\n"
                "python ${snapshot} lab > /tmp/interval-lab-before.json\n"
                "disk=nix/machine/test-machine/disk-key.enc.json\n"
                "secrets=nix/machine/test-machine/secrets.enc.json\n"
                "annotation=$(jq -r '.\"disk_key@_unencrypted\"' \"$disk\")\n"
                "timestamp=''${annotation##*modified_ts=}\n"
                "sops set \"$disk\" '[\"disk_key@_unencrypted\"]' "
                "\"\\\"interval=0sec modified_ts=$timestamp\\\"\"\n"
                "idr-rotate-keys test-machine\n"
                "python ${snapshot} enc > /tmp/interval-expired.json\n"
                "python ${snapshot} lab > /tmp/interval-lab-expired.json\n"
                "annotation=$(jq -r '.\"disk_key@_unencrypted\"' \"$disk\")\n"
                "timestamp=''${annotation##*modified_ts=}\n"
                "sops set \"$disk\" '[\"disk_key@_unencrypted\"]' "
                "\"\\\"interval=180day modified_ts=$timestamp\\\"\"\n"
                "sha256sum \"$disk\" \"$secrets\" > /tmp/not-expired.sha256\n"
                "idr-rotate-keys test-machine\n"
                "sha256sum --check /tmp/not-expired.sha256\n"
                "sops unset \"$secrets\" '[\"root_password@_unencrypted\"]'\n"
                "env IDR_ROTATION_DEFAULT_INTERVAL=30day idr-rotate-keys --force test-machine\n"
                "python ${snapshot} enc > /tmp/interval-default.json\n"
                "COMMANDS"
            )

        with subtest("existing intervals persist and the override applies to new annotations"):
            before = json.loads(operator("cat /tmp/interval-before.json"))
            expired = json.loads(operator("cat /tmp/interval-expired.json"))
            default = json.loads(operator("cat /tmp/interval-default.json"))
            assert all(value["interval"] == "90day" for value in before.values()), before
            for field in before:
                if field == "disk_key":
                    assert expired[field]["hash"] != before[field]["hash"]
                    assert expired[field]["interval"] == "0sec"
                    assert int(expired[field]["modified_ts"]) >= int(before[field]["modified_ts"])
                else:
                    assert expired[field] == before[field], field
                assert default[field]["hash"] != expired[field]["hash"], field
            assert default["root_password"]["interval"] == "30day"
            assert default["disk_key"]["interval"] == "180day"
            assert default["ssh_host_ed25519_key"]["interval"] == "90day"
            assert default["initrd_ssh_host_ed25519_key"]["interval"] == "90day"

        with subtest("the lab value of a rotated key is replaced before its own date, and no other"):
            lab_before = json.loads(operator("cat /tmp/interval-lab-before.json"))
            lab_expired = json.loads(operator("cat /tmp/interval-lab-expired.json"))
            for field in lab_before:
                if field == "disk_key":
                    assert lab_expired[field]["hash"] != lab_before[field]["hash"]
                    assert lab_expired[field]["hash"] != expired[field]["hash"]
                    assert lab_expired[field]["interval"] == "90day"
                else:
                    assert lab_expired[field] == lab_before[field], field

        with subtest("prepare local secrets on shell entry, then rotate local and CI credentials together"):
            operator(
                "install -m 0644 ${./fixtures/generated-secrets.nix} nix/machine/test-machine/config/generated.nix && "
                "git add nix/machine/test-machine/config/generated.nix"
            )
            operator("direnv exec . python ${./fixtures/rotate-generated.py}")

        with subtest("lab values come back where a secret is named by a generated public key"):
            pair = "nix/machine/test-machine/pair.lab.json"
            # The project's own key has to be there before anything is named by it.
            for module in ["${named false}", "${named true}"]:
                operator(
                    "install -m 0644 " + module + " nix/machine/test-machine/config/named.nix && "
                    "git add nix/machine/test-machine/config/named.nix && direnv exec . true"
                )
            before = json.loads(operator("cat " + pair))
            assert {"private", "private_pub_unencrypted", "named"} <= set(before), before
            # Without its lab file, the lab flavour is not evaluated.
            operator("git rm -qf " + pair + " && direnv exec . idr-rotate-keys --initialize --lab")
            after = json.loads(operator("cat " + pair))
            assert {"private", "private_pub_unencrypted", "named"} <= set(after), after
            assert after["private_pub_unencrypted"] != before["private_pub_unencrypted"]
      '';
    });
  };
}
