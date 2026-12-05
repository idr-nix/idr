# nix-grpc-store's own packages, from the pinned sources and their packaging
# (nix/packages there), built with the given nixpkgs.
#
# The daemon links the Nix libraries of `nix`, and opens connections to the
# nix-daemon behind it with them: its builds need that daemon to speak worker
# protocol 1.37. A plugin is built against the libraries of the Nix that
# loads it, one build per Nix, and comes with the loader that picks the build
# of the running Nix, or none.
{
  lib,
  pkgs,
  source,
  nix ? pkgs.nix,
}: let
  version = lib.fileContents "${source}/.version";
  scope = pkgs.callPackage "${source}/nix/packages" {
    nixPackages = nix.libs;
    inherit nix;
  };
  # The plugin relies on Nix's split libraries, and on store configuration
  # that Nix has since 2.31.
  supported = package: package ? libs.nix-store && package ? libs.nix-util && lib.versionAtLeast package.version "2.31";
  pluginFor = package:
    assert lib.assertMsg (supported package) "nix-grpc-store: no plugin for ${package.name or "this Nix"}: it needs upstream Nix 2.31 or newer, with its libraries as `libs`.";
      scope.pluginFor package;
  # Plugins for several Nix builds behind one loader. The loader is copied:
  # it finds the builds beside its own file, and a link would lead it to the
  # package of one build only.
  pluginsFor = packages: let
    builds = map pluginFor packages;
  in
    if lib.length builds == 1
    then lib.head builds
    else
      pkgs.symlinkJoin {
        name = "nix-grpc-store-plugins-${version}";
        paths = builds;
        postBuild = ''
          rm -f "$out"/lib/nix/plugins/nix-grpc-store-loader.*
          cp -L ${lib.head builds}/lib/nix/plugins/nix-grpc-store-loader.* "$out"/lib/nix/plugins/
        '';
      };
  # Ask the unwrapped Nix for its effective plugin list. The build hook and
  # any child Nix process inherit the combined setting through NIX_CONFIG.
  # The plugin takes the place of any other build of it there, such as the
  # machine's: with two builds in one process, Nix aborts or refuses to
  # register the grpc store twice. The probe loads the machine's loader, which
  # warns when it has no build for this Nix, so its output is shown only on
  # failure; other warnings come again from the Nix that runs.
  withPlugin = {
    name,
    nix,
    plugin,
    program ? lib.getExe' nix "nix",
  }:
    pkgs.writers.writeNuBin name ''
      def --wrapped main [...arguments] {
        let shown = (^${lib.getExe' nix "nix"} --extra-experimental-features nix-command config show plugin-files | complete)
        if $shown.exit_code != 0 {
          print --stderr --no-newline $shown.stderr
          exit $shown.exit_code
        }
        let configured = ($shown.stdout | str trim)
        let loaders = ["nix-grpc-store-loader.so" "nix-grpc-store-loader.dylib"]
        let others = ($configured | split row --regex '\s+' | where {|path|
          $path != "" and not ($loaders | any {|loader| ($path | path basename) == $loader or ($path | path join $loader | path exists) })
        })
        let plugins = ($others | append "${plugin}/lib/nix/plugins" | uniq | str join " ")
        $env.NIX_CONFIG = ([$env.NIX_CONFIG? $"plugin-files = ($plugins)"] | compact | str join "\n")
        exec ${program} ...$arguments
      }
    '';
  # Export the matching Nix under its own name.
  client = package: let
    plugin = pluginFor package;
  in
    (withPlugin {
      name = "nix-grpc";
      nix = package;
      inherit plugin;
    }).overrideAttrs (old: {
      passthru =
        (old.passthru or {})
        // {
          inherit plugin;
          nix = package;
        };
      meta = {
        description = "Nix ${package.version} with the grpc:// store";
        mainProgram = "nix-grpc";
        inherit (package.meta) platforms;
      };
    });

  tools = let
    base = scope.nix-tools-with-plugin;
    wrap = name: program:
      (withPlugin {
        inherit name program;
        nix = scope.evalJobsNix;
        plugin = scope.evalJobsPlugin;
      }).overrideAttrs (old: {
        passthru = (base.${name}.passthru or {}) // (old.passthru or {});
      });
    wrapped = {
      nix = wrap "nix" (lib.getExe' scope.evalJobsNix "nix");
      nix-eval-jobs = wrap "nix-eval-jobs" (lib.getExe' base.nix-eval-jobs "nix-eval-jobs");
      nix-fast-build = wrap "nix-fast-build" (lib.getExe' scope.fastBuildPinned "nix-fast-build");
    };
  in
    pkgs.symlinkJoin {
      inherit (base) name;
      paths = [base];
      postBuild = lib.concatStrings (lib.mapAttrsToList (name: wrapper: ''
          ln -sfn ${lib.getExe' wrapper name} "$out/bin/${name}"
        '')
        wrapped);
      passthru = base.passthru // wrapped;
    };
in {
  inherit version scope supported pluginFor pluginsFor client tools;
  # nix-grpc-daemon. A builder measures the free space of the file system of
  # the store behind it, also of a chroot store, whose root may be a dataset
  # of its own.
  server = scope.default.overrideAttrs (old: {
    patches = [./nix-grpc-store-min-free.patch] ++ old.patches or [];
  });
  plugin = pluginFor nix;
  nix-grpc = client nix;
  niks3 = pkgs.callPackage ./niks3.nix {};
}
