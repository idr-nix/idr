top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/broker.nix ./checks/cluster.nix];

  flake.modules.service.rabbitmq = lib.modules.importApply ./service-module.nix top;

  perSystem = {
    pkgs,
    system,
    ...
  }: {
    packages.idr-rabbitmq = pkgs.callPackage ./admin.nix {};

    checks.rabbitmq-evaluation = pkgs.runCommand "rabbitmq-evaluation" {
      alerts = import ./checks/evaluation.nix {inherit top lib system;};
    } "touch $out";
  };

  idr.reminders.rabbitmq-release = {
    description = ''
      Review the RabbitMQ module after the next NixOS release.

      Once nixpkgs follows that release, check that its rabbitmq-server is a
      supported rolling upgrade from the previous release's
      (https://www.rabbitmq.com/docs/upgrade), and that what the module
      relies on is unchanged: the calls in reconcile.erl, rotate.erl, startup.erl
      and broker.nu, `rabbitmq-diagnostics check_running`,
      `rabbitmqctl await_online_nodes`, `cluster_status`, `enable_feature_flag`,
      `list_feature_flags` and `forget_cluster_node`, `rabbitmq-upgrade drain`
      and `await_online_quorum_plus_one`, the explicit seed and unlimited
      retries of `rabbitmq_peer_discovery_k8s`, the settings
      `quorum_queue.continuous_membership_reconciliation.*` and
      `stream.replication.address_family`, and that a configured definitions
      file keeps RabbitMQ from creating `guest`. Run the rabbitmq-* checks.
    '';
    lastReviewedAt = 1796688000; # 2026-12-08 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
