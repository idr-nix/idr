# Tests of the alerts on certificates among the secrets, which promtool runs
# while a machine with a collector is built.
{lib, ...}: let
  day = 86400;
  certificate = machine: metric: value: {
    series = ''idr_secret_certificate_${metric}_seconds{source="idr-secrets", secret="web_cert", machine="${machine}"}'';
    values = "${toString value}x80";
  };
  at = time: alerts: {
    eval_time = time;
    alertname = "IdrSecretCertificateExpiring";
    exp_alerts =
      lib.mapAttrsToList (machine: left: {
        exp_labels = {
          inherit machine;
          source = "idr-secrets";
          secret = "web_cert";
        };
        exp_annotations.summary = "The certificate in the secret web_cert on ${machine} expires in ${left}. Renew it, as with idr-update-certs, and deploy.";
      })
      alerts;
  };
in {
  idr.telemetry.sources.idr-secrets.alerts.idr-secrets-certificates.tests = [
    {
      interval = "1d";
      input_series = [
        # Valid for 90 days, and for a year of which 40 days are left.
        (certificate "m1" "start" 0)
        (certificate "m1" "expiry" (90 * day))
        (certificate "m2" "start" (-325 * day))
        (certificate "m2" "expiry" (40 * day))
      ];
      alert_rule_test = [
        (at "9d" {})
        (at "12d" {m2 = "28d 0h 0m 0s";})
        (at "62d" {
          m1 = "28d 0h 0m 0s";
          m2 = "-22d 0h 0m 0s";
        })
      ];
    }
  ];
}
