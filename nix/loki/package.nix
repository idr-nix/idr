{
  grafana-loki,
  fetchFromGitHub,
}:
grafana-loki.overrideAttrs (final: old: {
  version = "3.7.10";
  src = fetchFromGitHub {
    owner = "grafana";
    repo = "loki";
    rev = "v${final.version}";
    hash = "sha256-hEzhXFejqJbDdQ5OyV2U2wqQyAm8IovbCoSMzumTeio=";
  };
  patches = (old.patches or []) ++ [./alertmanager-discovery.patch];
})
