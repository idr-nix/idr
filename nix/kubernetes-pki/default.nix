{
  lib,
  idr-lib,
}: let
  inherit (lib) mkOption;
  t = lib.types;
  inherit (idr-lib.types) secret;

  # What a module gives as a whole also has other attributes.
  partOf = isWhole: options: let
    part = t.submodule {inherit options;};
  in
    t.coercedTo (t.addCheck t.attrs isWhole) (lib.intersectAttrs options) part;

  # Also the `certificate` of a secret or an entry of `idr.certificates.<name>.issue`.
  leaf = partOf (given: given ? certPem) {
    cert = mkOption {
      type = secret;
      description = "PEM certificate chain, leaf first.";
    };
    certKey = mkOption {
      type = secret;
      description = "Private key of the leaf certificate.";
    };
  };

  apiType = required:
    t.submodule ({config, ...}: {
      options = {
        server = mkOption {
          type = t.strMatching "https://[^/[:space:]?#@]+(/[^?#[:space:]]*)?";
          description = "HTTPS URL of the API server, reachable before Service routing starts.";
        };
        caFile = mkOption {
          type = t.path;
          description = "Public PEM bundle for verifying the API server.";
        };
        tlsServerName = mkOption {
          type = t.nullOr t.nonEmptyStr;
          default = null;
          description = "Name to verify when it differs from the server URL's host.";
        };
        client = mkOption {
          type = t.nullOr leaf;
          default = null;
          apply = client:
            assert lib.assertMsg (!required || client != null || config.tokenFile != null) "A worker API connection needs client or tokenFile.";
              selectClient client config.tokenFile;
          description = "Client certificate and key for this API connection, mutually exclusive with tokenFile.";
        };
        tokenFile = mkOption {
          type = t.nullOr secret;
          default = null;
          description = "Bearer token read from a runtime file instead of a client certificate.";
        };
      };
    });

  # Also the `certificate` of an authority of `idr.secrets`.
  signer = partOf (given: given ? caBundle) {
    caCert = mkOption {
      type = t.path;
      description = "Single public PEM certificate of this worker signer.";
    };
    caKey = mkOption {
      type = secret;
      description = "Private signing key for this controller.";
    };
  };

  issuerOptions = {
    client = mkOption {
      type = t.path;
      description = "Public PEM bundle of the authorities that sign kubelet client certificates, as the API servers trust them.";
    };
    serving = mkOption {
      type = t.path;
      description = "Public PEM bundle of the authorities that sign kubelet HTTPS certificates, as the API servers trust them.";
    };
  };
  issuers = t.submodule {options = issuerOptions;};

  # Services of the mesh among the hosts of these URLs.
  meshPeers = urls: let
    peer = url: builtins.match "https?://([^/:]+[.])?([0-9a-f]{12})[.]mesh([:/].*)?" url;
  in
    lib.unique (map (found: builtins.elemAt found 1) (lib.filter (found: found != null) (map peer urls)));

  # Imported by a service that also runs without the mesh.
  needs = urls: dependents: {options, ...}: {
    config = lib.optionalAttrs (options ? idr.mesh) {
      idr.mesh = {
        dependencies = meshPeers urls;
        inherit dependents;
      };
    };
  };

  leafSecrets = pair: lib.optionals (pair != null) [pair.cert pair.certKey];
  selectClient = client: token:
    assert lib.assertMsg (client == null || token == null) "Set only one of client and tokenFile on a Kubernetes API connection."; client;
  apiSecrets = api: let
    token = api.tokenFile or null;
  in
    leafSecrets (selectClient (api.client or null) token) ++ lib.optional (token != null) token;

  kubeconfig = api: let
    token = api.tokenFile or null;
    client = selectClient (api.client or null) token;
    user =
      if client == null && token == null
      then "anonymous"
      else "client";
  in {
    apiVersion = "v1";
    kind = "Config";
    clusters = [
      {
        name = "api";
        cluster =
          {
            inherit (api) server;
            certificate-authority = "${api.caFile}";
          }
          // lib.optionalAttrs (api.tlsServerName or null != null) {
            tls-server-name = api.tlsServerName;
          };
      }
    ];
    # clientcmd.Validate requires a named user even for anonymous discovery.
    users = [
      {
        name = user;
        user =
          lib.optionalAttrs (client != null) {
            client-certificate = client.cert.path;
            client-key = client.certKey.path;
          }
          // lib.optionalAttrs (token != null) {tokenFile = token.path;};
      }
    ];
    contexts = [
      {
        name = "default";
        context = {
          cluster = "api";
          inherit user;
        };
      }
    ];
    current-context = "default";
  };
  kubeconfigFile = pkgs: api: pkgs.writeText "kubeconfig" (builtins.toJSON (kubeconfig api));

  # A duration as Kubernetes' flags take it, in whole hours, minutes and
  # seconds. Null for another form.
  seconds = duration: let
    parts =
      if lib.isString duration && duration != ""
      then builtins.match "(([0-9]+)h)?(([0-9]+)m)?(([0-9]+)s)?" duration
      else null;
    part = at: lib.toIntBase10 (lib.defaultTo "0" (builtins.elemAt parts at));
  in
    if parts == null
    then null
    else part 1 * 3600 + part 3 * 60 + part 5;

  # What a service that signs with the key of an authority asks of
  # `idr.secrets`: trust that outlasts what it signs, and a replacement that
  # every verifier knows before the first machine signs with it.
  issuing = {
    what,
    key,
    lifetime,
    setting,
  }: let
    kept = key.source.rotationKey or null;
    # Another kind of key has no certificate to prepare.
    managed = kept != null && (kept.rotates or false) && lib.hasSuffix "_ca_key" (key.source.key or "");
  in {
    retention = lib.optionals (lifetime != null) (idr-lib.issuerRetention key lifetime);
    assertions = lib.optionals managed [
      {
        assertion = lifetime != null;
        message = "${what}: write ${setting} in whole hours, minutes and seconds, such as 2160h. The trust of the authority ${kept.key} lasts as long.";
      }
      {
        assertion = (lib.importJSON kept.file) ? "${kept.key}_next_ca_cert_unencrypted";
        message = "${what}: declare nextOf for the authority ${kept.key} in its project and run idr-update-certs. Machines that a deployment has not reached yet then accept what the others sign after its replacement.";
      }
    ];
  };
in {
  inherit meshPeers needs leafSecrets apiSecrets kubeconfig kubeconfigFile seconds issuing;
  nodeAuthorityName = "node-authorities";
  # What the services of a control plane host ask for in
  # `idr.certificates.<name>.issue` of the API server, in whose network they
  # run: its HTTPS certificate, for its mesh ID and the address of the Service
  # `kubernetes`, and the identities with which they call.
  controlPlaneCertificates = {
    meshId,
    serviceAddresses,
    kubeletUser,
    proxyUser ? null,
    clusterDomain ? "cluster.local",
  }:
    {
      api.domains = ["${meshId}.mesh" "kubernetes" "kubernetes.default" "kubernetes.default.svc" "kubernetes.default.svc.${clusterDomain}"] ++ serviceAddresses;
      manager.client.commonName = "system:kube-controller-manager";
      scheduler.client.commonName = "system:kube-scheduler";
      kubelet.client.commonName = kubeletUser;
    }
    // lib.optionalAttrs (proxyUser != null) {proxy.client.commonName = proxyUser;};
  servingApproverResources = (import ./serving.nix {inherit lib idr-lib;}).resources;

  types = {
    inherit leaf issuers;
    nodeAuthorities = t.submodule {
      options =
        issuerOptions
        // {
          grace = mkOption {
            type = t.ints.unsigned;
            default = 300;
            description = "Seconds to keep trusting a removed worker authority while workers enroll again. Anyone with its signing key keeps access for this long. Set to zero to end trust immediately.";
          };
        };
    };
    api = apiType false;
    worker = t.submodule {
      options = {
        mode = mkOption {
          type = t.enum ["automatic" "preissued"];
          default = "automatic";
          description = "Whether kubelet uses the API client identity for bootstrap or directly for node access.";
        };
        issuers = mkOption {
          type = t.nullOr issuers;
          default = null;
          description = "In automatic mode, the bundles of the authorities that the cluster deploys for kubelet certificates. Kubelet enrolls again when one of its certificates has an authority that none of them contains.";
        };
        api = mkOption {
          type = apiType true;
          description = "API connection with a credential for this node only.";
        };
        clientCAFile = mkOption {
          type = t.path;
          description = "Public PEM bundle for clients of the kubelet HTTPS endpoint.";
        };
        serving = mkOption {
          type = t.nullOr leaf;
          default = null;
          description = "Kubelet serving certificate, or null to request one from the kubelet-serving signer in automatic mode.";
        };
      };
    };
    signers = t.submodule {
      options = {
        client = mkOption {
          type = signer;
          description = "Signer of kubelet client certificates.";
        };
        serving = mkOption {
          type = t.nullOr signer;
          default = null;
          description = "Signer of independently approved kubelet serving certificates.";
        };
      };
    };
  };

  worker = {
    pkgs,
    credentials,
    kubeconfigPath ? null,
  }: let
    inherit (credentials) api serving clientCAFile;
    automatic = credentials.mode == "automatic";
    file = toString (kubeconfigFile pkgs api);
  in
    assert lib.assertMsg (apiSecrets api != []) "A worker needs API credentials.";
    assert lib.assertMsg (automatic || (api.tokenFile or null) == null) "A kubelet can use tokenFile only for automatic enrollment.";
    assert lib.assertMsg (automatic || serving != null) "A preissued kubelet needs a serving certificate.";
    assert lib.assertMsg (!automatic || (lib.isString kubeconfigPath && lib.hasPrefix "/" kubeconfigPath)) "Automatic kubelet enrollment needs an absolute writable kubeconfigPath."; {
      flags =
        {
          kubeconfig =
            if automatic
            then kubeconfigPath
            else file;
        }
        // lib.optionalAttrs automatic {bootstrap-kubeconfig = file;};
      settings =
        {
          rotateCertificates = automatic;
          serverTLSBootstrap = serving == null;
          authentication.x509.clientCAFile = "${clientCAFile}";
        }
        // lib.optionalAttrs (serving != null) {
          tlsCertFile = serving.cert.path;
          tlsPrivateKeyFile = serving.certKey.path;
        };
      secrets = apiSecrets api ++ leafSecrets serving;
    };

  controller = signers: let
    enabled = lib.optionalAttrs (signers != null) (
      {inherit (signers) client;}
      // lib.optionalAttrs (signers.serving or null != null) {inherit (signers) serving;}
    );
  in {
    flags =
      lib.concatMapAttrs (name: ca: {
        "cluster-signing-kubelet-${name}-cert-file" = "${ca.caCert}";
        "cluster-signing-kubelet-${name}-key-file" = ca.caKey.path;
      })
      enabled;
    secrets = map (ca: ca.caKey) (lib.attrValues enabled);
  };

  # The native selfnodeclient recognizer compares the authenticated username
  # with the requested CN. The nodeclient permission skips that check.
  enrollmentBindings = names: let
    group = "rbac.authorization.k8s.io";
    subjects = map (name: {
      kind = "User";
      apiGroup = group;
      name = "system:node:${name}";
    }) (lib.unique names);
    binding = name: role: {
      apiVersion = "${group}/v1";
      kind = "ClusterRoleBinding";
      metadata.name = "idr:kubelet-${name}";
      inherit subjects;
      roleRef = {
        kind = "ClusterRole";
        apiGroup = group;
        name = role;
      };
    };
  in [
    (binding "bootstrap" "system:node-bootstrapper")
    (binding "renewal" "system:certificates.k8s.io:certificatesigningrequests:selfnodeclient")
  ];
}
