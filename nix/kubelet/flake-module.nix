top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules = {
    service.local-pods = lib.modules.importApply ./local-pods.nix top;
    service.kubelet = lib.modules.importApply ./service-module.nix top;
    nixos.kubelet = lib.modules.importApply ./nixos-module.nix top;
  };
  perSystem = {pkgs, ...}: {
    idr.packages.idr-kubelet-manifests = {
      package = pkgs.callPackage ./manifests {};
      update = pkgs.writers.writeNu "update-idr-kubelet-manifests" ''
        ^nix flake update nixpkgs
      '';
    };
    idr.packages.idr-kubelet-budget = {
      package = pkgs.callPackage ./budget {};
      # Match the merge and quantity libraries to the Kubernetes pin.
      update = pkgs.writers.writeNu "update-idr-kubelet-budget" ''
        ^nix flake update nixpkgs
      '';
    };
  };
  idr.reminders.kubelet-manifests = {
    description = ''
      Check whether kubelet or a Kubernetes library exports the decoding of a
      static Pod file with its defaults and UID, and if so, use it in place of
      the function that nix/kubelet/manifests/default.nix appends to
      pkg/kubelet/config/file.go. Until then, check in the pinned source that
      applyDefaults in pkg/kubelet/config/common.go still derives the UID,
      that DecodeLocalPod calls it as extractFromFile does, and that
      nix/kubelet/manifests/main.go and nix/kubelet/budget/main.go register
      the feature gates that cmd/kubelet/app/server.go and
      pkg/kubelet/server/server.go add. Build kubelet-local: its unchanged Pods must survive a restart of kubelet.
    '';
    lastReviewedAt = 1798156800; # 2026-12-25 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
  idr.reminders.kubelet-validation = {
    description = ''
      Check whether kubelet now has an offline configuration validation command.
      Until then, check cmd/kubelet/app/server.go in the pinned source:
      run must validate settings before acquiring the lock and acquire it
      before constructing clients. Replace the lock probe in
      nix/kubelet/service-module.nix when an upstream command covers it.
      Build kubelet-evaluation and verify that unknown fields and inverted
      image GC thresholds still fail validation.
    '';
    lastReviewedAt = 1797292800; # 2026-12-15 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
}
