top: {lib, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: let
    project = config.checks.mk-project;
    probeBefore = pkgs.writeTextDir "input" "before";
    probeAfter = pkgs.writeTextDir "input" "after";
  in {
    checks.documentation-search = pkgs.testers.runNixOSTest ({config, ...}: let
      inherit (config.node.pkgs.stdenv.hostPlatform) system;
    in {
      imports =
        (with top.self.modules.nixosTest; [base operator])
        ++ [
          (lib.modules.importApply ./fixtures/documentation-project.nix {
            inherit project;
            inherit (top.self.packages.${system}) mdbook;
            inherit (pkgs.stdenv.hostPlatform) isLinux;
            extraSetup = ''
              mkdir -p nix/documentation-example
              cp --no-preserve=mode ${./fixtures/documentation-search/flake-module.nix} nix/documentation-example/flake-module.nix
              sed -i '/^  inputs = {/a\    archive.follows = "nixpkgs";' flake.nix
              sed -i '/^  inputs = {/a\    snapshot-probe = { url = "path:${probeBefore}"; flake = false; };' flake.nix
            '';
          })
        ];

      name = "documentation-search";
      idr.test.storePaths = [top.self.packages.${system}.default probeBefore probeAfter];
      idr.test.direnv.offline = true;

      testScript = ''
        import json
        import shlex

        def operator(command):
            return machine.succeed(
                "su - operator -c " + shlex.quote("cd project && " + command),
                timeout=900,
            )

        def shell(command):
            return operator("direnv exec . sh -c " + shlex.quote(command)).strip()

        def search(*arguments):
            return json.loads(shell("idr-search " + shlex.join(arguments)))

        start_all()
        machine.wait_for_unit("idr-project-fixture.service")
        machine.succeed("ip -4 route flush default; ip -6 route flush default")
        operator("nix --offline flake lock --allow-dirty-locks")
        operator("direnv allow")

        with subtest("build catalogs offline on shell entry and retain their closures"):
            shell('"$IDR_BACKGROUND_BUILD" wait')
            roots = shell('printf %s "$IDR_GCROOT"')
            snapshot = shell('printf %s "$IDR_SEARCH_SNAPSHOT"')
            for tool in ["mdbook", "nixdoc", "nixd"]:
                assert shell(tool + " 'offline test'") == tool + ":offline test", tool

            option = search("options", "services.documentationExample.greeting", "-i", "project", "-c", "nixos", "-e", "-C", "-j")
            assert option["total"] == 1 and option["stale"] is False and option["snapshot"] == snapshot, option
            result = option["results"][0]
            assert result["name"] == "services.documentationExample.greeting", result
            assert result["description"] == "Greeting shown by the documentation search example.", result
            assert "Hello from the project" in result["details"]["default"]["text"], result
            openssh = search("options", "services.openssh.enable", "-i", "archive", "-e", "-C", "-j")
            assert openssh["total"] == 1 and openssh["results"][0]["input"] == "archive", openssh
            assert "OpenSSH" in openssh["results"][0]["description"], openssh
            ripgrep = search("packages", "ripgrep", "-i", "archive", "-e", "--cached", "-j")
            assert ripgrep["total"] == 1 and ripgrep["stale"] is False and ripgrep["results"][0]["input"] == "archive", ripgrep
            # The store cannot copy a FIFO. Editor completion must ignore local state.
            operator("mkdir -p .data && mkfifo .data/editor-probe")
            editor = search("editor", "test-machine", "--vscode")
            expr = editor["nix.serverSettings"]["nixd"]["options"]["nixos"]["expr"]
            assert operator("nix eval --offline --impure --expr " + shlex.quote(expr + " ? services.openssh.enable")).strip() == "true", editor

            live = set(machine.succeed("nix-store --gc --print-live").splitlines())
            for kind in ["package", "option"]:
                manifest = operator(f"readlink -f {roots}/search-{kind}-catalog").strip()
                assert manifest in live, manifest
                for entry in json.loads(operator(f"cat {manifest}"))["entries"]:
                    assert entry["index"] in live, entry

            probe = "--offline --no-write-lock-file --override-input snapshot-probe path:${probeAfter}"
            override = operator(f"nix build {probe} --no-link --print-out-paths .#default").strip()
            exports = operator(f"cat {override}/env.bash").splitlines()
            changed = next(line for line in exports if line.startswith("export IDR_SEARCH_SNAPSHOT="))
            changed = changed.split("=", 1)[1].strip("'")
            assert changed and changed != snapshot, changed
            dependencies = operator(f"nix eval {probe} --raw .#default.passthru.deps.documentation-inputs.outPath")
            assert dependencies == operator(f"readlink -f {roots}/documentation-inputs").strip(), dependencies
      '';
    });
  };
}
