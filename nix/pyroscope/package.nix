{
  pyroscope,
  fetchFromGitHub,
}:
pyroscope.overrideAttrs (final: old: {
  version = "2.4.3";
  src = fetchFromGitHub {
    owner = "grafana";
    repo = "pyroscope";
    rev = "v${final.version}";
    hash = "sha256-tLO51OhFvcYHJWb7T7wLslQdKLWkWzxGpoJdAS73/44=";
  };
  vendorHash = "sha256-/gwcnBXACNB8fBX/yDQrDIsVm8IkDooa6hXsrReJXIc=";
  patches = (old.patches or []) ++ [./grpc-shutdown.patch];
})
