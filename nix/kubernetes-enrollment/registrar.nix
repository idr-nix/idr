top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  k = top.idr-lib.kubernetes;
  cfg = config.idr.kubernetes-registrar;
  c = import ./common.nix {inherit top lib cfg systemdPackage;};
  inherit (cfg) workers namespace bootstrapNamespace agentNamespace;
  inherit (c) pkgs group;
  secrets = c.secrets ++ k.leafSecrets cfg.serving;
  role = "idr:worker-registrar";
  unit = config.systemd.unitName;
  metrics = "/run/${unit}/metrics.prom";
  retiring = cfg.retired ++ cfg.revoked;
  # Rights for the listed workers' objects alone
  named = resources: verbs: names:
    lib.optional (names != []) {
      apiGroups = [""];
      inherit resources verbs;
      resourceNames = names;
    };
  workerName = types.strMatching "[a-z0-9]([a-z0-9-]{0,43}[a-z0-9])?[.][a-f0-9]{12}[.]mesh";
  alerts = {
    IdrKubernetesRevocationPending = {
      expr = ''idr_kubernetes_registrar_revocations_pending{source="${unit}"} > 0'';
      for = "2m";
      annotations.summary = "{{ $labels.source }} on {{ $labels.machine }} cannot confirm removal of {{ $value }} revoked workers. Check its journal and the Nodes immediately.";
    };
    IdrKubernetesRegistrarCPU = {
      expr = ''rate(idr_kubernetes_registrar_cpu_seconds_total{source="${unit}"}[5m]) > 0.5'';
      for = "5m";
      annotations.summary = "{{ $labels.source }} on {{ $labels.machine }} uses over half a CPU. Check enrollment attempts and retirement times.";
    };
    IdrKubernetesRetirementPending = {
      expr = ''idr_kubernetes_registrar_retirements{source="${unit}",state="pending"} > 0'';
      for = "2h";
      annotations.summary = "{{ $value }} workers that {{ $labels.source }} on {{ $labels.machine }} is to retire still run, or their retirement fails. Its journal names them.";
    };
    IdrKubernetesRegistrarSlow = {
      expr = let
        sum = metric: ''sum by (source, machine) (rate(idr_kubernetes_registrar_${metric}_total{source="${unit}"}[30m]))'';
      in "${sum "request_seconds"} / ${sum "requests"} > 10";
      for = "15m";
      annotations.summary = "{{ $labels.source }} on {{ $labels.machine }} takes {{ $value | humanizeDuration }} per request for worker credentials. Requests fail after 20 seconds.";
    };
  };
  policy =
    {
      registryVersion = 2;
      inherit (cfg) workers ipv4Pool namespace configMap cluster bootstrapNamespace agentNamespace agentRole;
      prefix = config.idr.mesh.ipv6Prefix;
    }
    // lib.optionalAttrs (cfg.closedPools != []) {inherit (cfg) closedPools;};
  digest = builtins.hashString "sha256" (builtins.toJSON policy);
  settings = pkgs.writeTextFile {
    name = "registrar.json";
    text = builtins.toJSON (c.settings
      // policy
      // {
        inherit role digest metrics;
        inherit (cfg) port retired revoked;
        cert = cfg.serving.cert.path;
        key = cfg.serving.certKey.path;
      });
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${c.program} validate "$target"
    '';
  };
  namespaces = [namespace bootstrapNamespace] ++ lib.optional (cfg.agentRole != null) agentNamespace;
  accounts = ns: permission:
    c.grant ns role ([
        {
          apiGroups = [""];
          resources = ["serviceaccounts"];
          verbs = ["get" "create"];
        }
        {
          apiGroups = [""];
          resources = ["serviceaccounts/token"];
          verbs = ["create"];
        }
      ]
      ++ named ["serviceaccounts"] ["delete"] retiring)
    ++ [
      {
        apiVersion = "${group}/v1";
        kind = "ClusterRoleBinding";
        metadata.name = "idr:${ns}";
        roleRef = {
          apiGroup = group;
          kind = "ClusterRole";
          name = permission;
        };
        subjects = [
          {
            kind = "Group";
            apiGroup = group;
            name = "system:serviceaccounts:${ns}";
          }
        ];
      }
    ];
  cluster = c.grant null role ([
      {
        apiGroups = [""];
        resources = ["nodes"];
        verbs = ["get"];
      }
    ]
    ++ named ["nodes"] ["delete"] retiring
    ++ [
      {
        apiGroups = [group];
        resources = ["clusterroles"];
        resourceNames = [role] ++ lib.optional (cfg.agentRole != null) cfg.agentRole;
        verbs = ["get"];
      }
    ]
    ++ lib.optional (cfg.agentRole != null) {
      apiGroups = [group];
      resources = ["clusterrolebindings"];
      resourceNames = ["idr:${agentNamespace}"];
      verbs = ["get"];
    });
  registryNamespace = {
    apiVersion = "v1";
    kind = "Namespace";
    metadata.name = namespace;
  };
  initialRegistry = {
    apiVersion = "v1";
    kind = "ConfigMap";
    metadata = {
      inherit namespace;
      name = cfg.configMap;
    };
    immutable = true;
    data."registry.json" = builtins.toJSON {
      version = 2;
      inherit (cfg) cluster;
    };
  };
  guard = name: resourceRules: validation: [
    {
      apiVersion = "admissionregistration.k8s.io/v1";
      kind = "ValidatingAdmissionPolicy";
      metadata = {inherit name;};
      spec = {
        failurePolicy = "Fail";
        matchConstraints.resourceRules = map (rule:
          {
            apiVersions = ["v1"];
            scope = "*";
          }
          // rule)
        resourceRules;
        validations = [validation];
      };
    }
    {
      apiVersion = "admissionregistration.k8s.io/v1";
      kind = "ValidatingAdmissionPolicyBinding";
      metadata = {inherit name;};
      spec = {
        policyName = name;
        validationActions = ["Deny"];
      };
    }
  ];
  admission =
    # Retirement only updates records, and recreated records do not work: they
    # name the UIDs of the originals. So no one deletes the registry, an
    # administrator neither. The policy judges the object, since admission
    # leaves request.name empty for the items of a collection delete.
    guard "idr-worker-registry-${namespace}" [
      {
        apiGroups = [""];
        resources = ["namespaces" "configmaps"];
        operations = ["DELETE"];
      }
    ] {
      expression = ''request.resource.resource == "namespaces" ? oldObject.metadata.name != "${namespace}" : (oldObject.metadata.namespace != "${namespace}" || (oldObject.metadata.name != "${cfg.configMap}" && !oldObject.metadata.name.startsWith("${cfg.configMap}.")))'';
      message = "The worker registry exists only in this cluster's database. Restore it with etcd instead of deleting it.";
    }
    # Until its credentials expire, a stolen machine could register its Node
    # again or get a certificate from a new authority.
    ++ guard "idr-revoked-workers-${namespace}" [
      {
        apiGroups = [""];
        resources = ["nodes"];
        operations = ["CREATE"];
      }
      {
        apiGroups = ["certificates.k8s.io"];
        resources = ["certificatesigningrequests"];
        operations = ["CREATE"];
      }
    ] {
      expression = let
        users = lib.concatMap (name: ["system:node:${name}" "system:serviceaccount:${bootstrapNamespace}:${name}"]) cfg.revoked;
      in "request.resource.resource == \"nodes\" ? !(object.metadata.name in ${builtins.toJSON cfg.revoked}) : !(request.userInfo.username in ${builtins.toJSON users})";
      message = "This worker is revoked in the registrar's configuration.";
      reason = "Forbidden";
    };
  resources =
    map (name: {
      apiVersion = "v1";
      kind = "Namespace";
      metadata = {inherit name;};
    })
    (lib.tail namespaces)
    ++ c.grant namespace role [(c.ledger ["get" "create" "update"])]
    ++ lib.optionals (cfg.retired != []) (c.grant "kube-node-lease" role [
      {
        apiGroups = ["coordination.k8s.io"];
        resources = ["leases"];
        resourceNames = cfg.retired;
        verbs = ["get"];
      }
    ])
    ++ accounts bootstrapNamespace "system:node-bootstrapper"
    ++ lib.optionals (cfg.agentRole != null) (accounts agentNamespace cfg.agentRole)
    ++ map (o:
      if o.kind == "ClusterRole"
      then
        lib.recursiveUpdate o {
          metadata.annotations =
            {idr-policy-sha256 = digest;}
            // lib.optionalAttrs (cfg.agentRole != null) {
              idr-agent-grant = "${agentNamespace}/${cfg.agentRole}";
            };
        }
      else o)
    cluster;
in {
  _class = "service";
  key = toString ./registrar.nix;
  imports = with top.self.modules.service; [preset telemetry];
  options.idr.kubernetes-registrar =
    c.options
    // {
      workers = mkOption {
        type = types.attrsOf (types.enum ["mesh" "physical"]);
        default = {};
        description = "Trusted mesh service IDs and the Pod transport each uses.";
      };
      closedPools = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["222222222222"];
        description = "Mesh service IDs in workers for which only workers already bound to a Node may renew. Use after a theft to stop new enrollments even over retained mesh links.";
      };
      ipv4Pool = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Dedicated private IPv4 CIDR for this cluster's dual-stack mesh workers. Null selects IPv6 only.";
      };
      port = mkOption {
        type = types.port;
        default = 9443;
        description = "Mesh HTTPS registration port.";
      };
      retired = mkOption {
        type = types.listOf workerName;
        default = [];
        example = ["x7k2.222222222222.mesh"];
        description = "Workers to retire for good, by Node name. The registrar retires each once no kubelet runs it, then deletes its Node and service accounts. Its name and key stay reserved.";
      };
      retirement = mkOption {
        type = types.package;
        readOnly = true;
        description = "Command `idr-retire-<registrar> KUBECONFIG NODE` for retiring an offline worker with the caller's API identity.";
      };
      revoked = mkOption {
        type = types.listOf workerName;
        default = [];
        description = "Workers to retire at once, even while they run, such as that of a stolen machine. The API then refuses their Nodes and certificate requests.";
      };
      serving = mkOption {
        type = k.types.leaf;
        description = "TLS leaf for the registrar mesh service.";
      };
      bootstrapNamespace = mkOption {
        type = c.name;
        default = "idr-node-bootstrap";
        description = "Reserved namespace for worker bootstrap identities.";
      };
      agentNamespace = mkOption {
        type = c.name;
        default = "idr-node-agents";
        description = "Reserved namespace for node-bound agent identities.";
      };
      agentRole = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        description = "Existing Cilium agent ClusterRole. Null disables agent issuance.";
      };
      enrollment = mkOption {
        type = types.raw;
        readOnly = true;
        description = "Enrollment reference for the kubelet serving approver and its grant helper.";
      };
      initialRegistry = mkOption {
        type = types.raw;
        readOnly = true;
        description = "Initial empty registry for a one-time create in a new cluster. Never apply over existing state.";
      };
      bootstrap = mkOption {
        type = types.package;
        readOnly = true;
        description = "Public enrollment bootstrap directory with separate first-use Namespace, immutable registry header, renewable grants and the admission policies that keep the registry from deletion and refuse revoked workers.";
      };
    };
  config = {
    assertions = [
      {
        assertion = config.idr.mesh.enable && lib.all (id: builtins.match "[a-f0-9]{12}" id != null && config.idr.mesh.peers ? ${id} && !config.idr.mesh.peers.${id}.link) (lib.attrNames workers);
        message = "Worker registration requires a mesh service and a direct mesh peer for each trusted worker ID.";
      }
      {
        assertion = lib.all (id: workers ? ${id}) cfg.closedPools;
        message = "Close only pools declared in idr.kubernetes-registrar.workers.";
      }
      {
        assertion = lib.allUnique namespaces && lib.all (ns: !lib.elem ns ["default" "kube-system" "kube-public" "kube-node-lease"]) namespaces && c.secrets != [] && !lib.elem cfg.agentRole [role "cluster-admin" "admin" "edit" "system:node" "system:node-bootstrapper"];
        message = "Use separate, dedicated namespaces, a registrar API client and an agent-only ClusterRole.";
      }
    ];
    idr.kubernetes-registrar = {
      inherit initialRegistry;
      retirement = pkgs.writers.writeNuBin "idr-retire-${unit}" ''
        def main [kubeconfig: path, node: string] {
          ^${c.program} retire ${settings} $kubeconfig $node
        }
      '';
      resources = [registryNamespace] ++ resources;
      enrollment = {inherit (cfg) namespace configMap cluster bootstrapNamespace;};
      bootstrap = pkgs.linkFarm "worker-bootstrap" (lib.mapAttrsToList (name: value: {
          name = "enrollment/${name}.json";
          path = pkgs.writers.writeJSON "${baseNameOf name}.json" value;
        }) {
          "new/namespace" = registryNamespace;
          "new/registry" = initialRegistry;
          grants = {
            apiVersion = "v1";
            kind = "List";
            items = resources;
          };
          admission = {
            apiVersion = "v1";
            kind = "List";
            items = admission;
          };
        });
    };
    idr.mesh.dependencies = k.meshPeers [cfg.api.server];
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) secrets);
    idr.telemetry = {
      metrics.registrar = {
        format = "prometheus";
        file = metrics;
      };
      alerts.idr-kubernetes-registrar.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    };
    process.argv = [c.program "serve" (toString settings)];
    systemd.service.serviceConfig = {
      SupplementaryGroups = lib.unique (map (s: s.group) secrets);
      RuntimeDirectory = unit;
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };
}
