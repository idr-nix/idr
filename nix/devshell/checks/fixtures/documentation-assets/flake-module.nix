top: _: {
  perSystem = {config, ...}: {
    idr.documentation.assets = [
      "docs/assets"
      "LICENSE"
    ];
    packages.docs-without-copies = config.packages.idr-docs.override {
      sources = false;
      manuals = false;
    };
  };
  # Documents options declared in an input of IDR.
  flake.modules.nixos.secrets-example = {imports = [top.inputs.idr.modules.nixos.sops];};
}
