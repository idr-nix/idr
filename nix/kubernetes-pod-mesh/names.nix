# Names that the cluster objects, the admission policies and the workers share.
rec {
  group = "idr.io";
  apiVersion = "${group}/v1";
  # On a Pod: annotation, label, readiness gate and the optional scheduling resource.
  key = "idr.io/pod-mesh";
  report = "idr.io/pod-mesh-state";
  finalizer = key;
  # On cluster objects: the declaration they belong to, which only bootstrap
  # writes, and the last deployment that asked to retry a rotation.
  declaration = "idr.io/pod-mesh-declaration";
  retry = "idr.io/pod-mesh-retry";
  # A label that admission sets from the spec.
  namespace = "idr.io/pod-mesh-namespace";
  probe = "idr.io/pod-mesh-probe";
  # On a native Secret: the generation of its content.
  credentialGeneration = "idr.io/credential-generation";
  # Kubelets cannot set labels below this prefix on their own Node.
  protectedLabel = "idr.io.node-restriction.kubernetes.io";
  capability = template: "pod-mesh-${template}";
  driver = "mesh.idr.io";
  registry = "approved";
  volume = "idr-mesh";
  trustVolume = "${volume}-trust";
  credentialVolume = name: "${volume}-${name}";
  view = "/run/idr-mesh";
  # What the containers of `trustContainers` read by default.
  trustBundle = "${view}/certs/ca-certificates.crt";
  trustVariables = ["SSL_CERT_FILE" "NIX_SSL_CERT_FILE" "REQUESTS_CA_BUNDLE" "NODE_EXTRA_CA_CERTS"];
  # The credential that stands for the gateways' authorities.
  trust = "trust";
  # What a reload can send to an application, with Linux's numbers.
  signals = {
    SIGHUP = 1;
    SIGINT = 2;
    SIGQUIT = 3;
    SIGUSR1 = 10;
    SIGUSR2 = 12;
    SIGALRM = 14;
    SIGTERM = 15;
    SIGCONT = 18;
    SIGWINCH = 28;
  };
}
