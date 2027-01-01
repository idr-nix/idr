# The default alerts on the operations that step-ca counts in its own metrics.
{
  config,
  lib,
  ...
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either;
  inherit (config.idr) telemetry;
  unit = config.systemd.unitName;
  own = ''source=${builtins.toJSON unit},endpoint="step-ca"'';
  server = "step-ca {{ $labels.source }} on {{ $labels.machine }}";
  # Empty if step-ca fails before it knows the provisioner.
  provisioner = ''{{ or $labels.exported_provisioner $labels.provisioner "(unknown)" }}'';
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);

  operationFailing = {
    kind,
    operation,
  }: let
    count = selected: "sum by (machine, source, provisioner, exported_provisioner) (${selected})";
    increase = matchers: "increase(step_ca_${kind.metric}_${operation.metric}_total{${own}${matchers}}[10m])";
    failed = count (either "success" (label: ''${label}="false"'') (failure: increase ",${failure}"));
  in
    lib.nameValuePair "IdrStepCa${kind.alert}${operation.alert}Failing" {
      expr = ''
        ${failed} / ${count (increase "")} > 0.1
        and ${failed} >= 3
      '';
      for = "15m";
      annotations.summary = "${server} repeatedly fails to ${operation.verb} ${kind.name} certificates for provisioner ${provisioner}. Check the journal for a policy refusal, a signing error or a failed webhook.";
    };
in {
  _class = "service";
  # A ruler takes a group of one name only if every machine with the source
  # declares it alike, so the rules depend on no setting.
  config.idr.telemetry.alerts = lib.mkIf (telemetry.collecting && telemetry.metrics ? step-ca) {
    idr-step-ca-operations.rules = defaults (lib.listToAttrs (lib.mapCartesianProduct operationFailing {
        kind = [
          {
            alert = "X509";
            metric = "x509";
            name = "X.509";
          }
          {
            alert = "Ssh";
            metric = "ssh";
            name = "SSH";
          }
        ];
        operation = [
          {
            alert = "Signing";
            metric = "signed";
            verb = "sign";
          }
          {
            alert = "Renewal";
            metric = "renewed";
            verb = "renew";
          }
          {
            alert = "Rekey";
            metric = "rekeyed";
            verb = "rekey";
          }
        ];
      })
      // {
        IdrStepCaKmsFailing = {
          expr = "sum by (machine, source) (increase(step_ca_kms_errors{${own}}[10m])) >= 3";
          for = "15m";
          annotations.summary = "${server} reports repeated signing errors. Check its journal and access to the key or key management service.";
        };
      });
  };
}
