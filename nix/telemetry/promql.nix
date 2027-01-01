# PromQL for a metric's own label, which is exported_<label> if the operator's
# telemetry labels have one of its name.
{lib}: rec {
  # `matchers` takes the label's name, `query` the selector.
  either = label: matchers: query:
    lib.concatStringsSep " or " [
      (query ''exported_${label}="",${matchers label}'')
      (query ''exported_${label}!="",${matchers "exported_${label}"}'')
    ];

  # `status` is the operator and value that status_code has to match.
  eitherRouteAndStatus = routes: status: query:
    either "route" routes (route:
      either "status_code" (label: "${label}${status}") (statusCode: query "${route},${statusCode}"));

  # The label's value in an annotation.
  value = label: "{{ or $labels.exported_${label} $labels.${label} }}";
}
