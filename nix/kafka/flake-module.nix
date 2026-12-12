top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [
    ./checks/evaluation.nix
    ./checks/replicas.nix
  ];

  flake.modules.service = {
    kafka = lib.modules.importApply ./service-module.nix top;
    kafka-client = lib.modules.importApply ./client.nix top;
  };

  idr.reminders.kafka-kcat-avro = {
    description = ''
      Check whether nixpkgs builds kcat with its default Avro support. The
      Kafka readiness probe disables Avro because libserdes fails to build
      against glibc 2.44.

      Build pkgs.kcat, then remove the kcat override in
      nix/kafka/service-module.nix and run kafka-replicas.
    '';
    lastReviewedAt = 1796860800;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
}
