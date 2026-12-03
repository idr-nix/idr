top: {lib, ...}: {
  defaults = {pkgs, ...}: let
    components = top.inputs.determinate-nix.lib.makeComponents {inherit pkgs;};
    wasmtime = components.callPackage ({wasmtime}: wasmtime) {};
    testNix = components.overrideScope (_: prev: {
      # The nixpkgs Cargo hook links zstd-sys against the system libzstd.
      wasmtime = wasmtime.overrideAttrs (old: {
        nativeBuildInputs = old.nativeBuildInputs ++ [pkgs.pkg-config];
        buildInputs = (old.buildInputs or []) ++ [pkgs.zstd];
      });
      # libstore's build/ contains sources. Give Meson a separate build tree.
      nix-store = prev.nix-store.overrideAttrs {mesonBuildDir = "build-meson";};
    });
  in {
    nix = {
      package = testNix.nix-cli;
      settings = {
        experimental-features = ["nix-command" "flakes" "parallel-eval"];
        eval-cores = 12;
        lazy-trees = true;
        sandbox = true;
        sandbox-fallback = false;
        substituters = lib.mkForce [];
      };
    };
  };
}
