# The alerts of the source idr-secrets on the certificates among the secrets.
let
  own = metric: ''${metric}{source="idr-secrets"}'';
in {
  # A third of the validity is left, or 30 days of a long one. Renewed in
  # time, as after 30 of 90 days, a certificate never comes this far.
  IdrSecretCertificateExpiring = {
    expr = "${own "idr_secret_certificate_expiry_seconds"} - time() < clamp_max((${own "idr_secret_certificate_expiry_seconds"} - ${own "idr_secret_certificate_start_seconds"}) / 3, 30 * 86400)";
    annotations.summary = "The certificate in the secret {{ $labels.secret }} on {{ $labels.machine }} expires in {{ $value | humanizeDuration }}. Its service could not renew it, or it waits for idr-update-certs and a deployment.";
  };
  # The daily run starts within an hour after midnight.
  IdrSecretCertificateMetricsStale = {
    expr = ''time() - node_textfile_mtime_seconds{source="idr-secrets", file=~".*/certificates[.]prom"} > 26 * 3600'';
    annotations.summary = "{{ $labels.file }} on {{ $labels.machine }} has not been written for more than a day.";
  };
}
