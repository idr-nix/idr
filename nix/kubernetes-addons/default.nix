idr-lib: pkgs: {
  namespace ? "idr-addons",
  clusterDomain ? "cluster.local",
  dnsIPs ? ["10.96.0.10"],
  localDNSIPs ? ["10.96.0.11"],
  retireLocalDNS ? false,
  upstreams ? [],
  agentNamespace ? "idr-node-agents",
  agentUsers ? [],
  patches ? {},
}: let
  inherit (pkgs) lib;
  inherit (idr-lib) isIPv4 isIPv6;
  release = lib.importJSON ./release.json;
  cilium = lib.importJSON ../cilium/release.json;
  package = pkgs.callPackage ./package.nix {};
  crds = (pkgs.callPackage ../cilium/package.nix {}).crds;
  cache = localDNSIPs != [];
  families = map (ip:
    if isIPv4 ip
    then "IPv4"
    else if isIPv6 ip
    then "IPv6"
    else throw "Invalid DNS Service IP ${ip}");
  stack = families dnsIPs;
  agentRole = "cilium";
  agentGroups = lib.optional (agentNamespace != null) "system:serviceaccounts:${agentNamespace}";
  agent = {
    k8s-namespace = namespace;
    # The watcher defaults to kube-system independently of k8s-namespace.
    # The chart configures the operator. Nix owns the actual agent flags.
    config-sources = builtins.toJSON [
      {
        kind = "config-map";
        inherit namespace;
        name = "cilium-config";
      }
    ];
    enable-drift-checker = false;
    kube-proxy-replacement = true;
    enable-ipv4 = lib.elem "IPv4" stack;
    enable-ipv6 = lib.elem "IPv6" stack;
  };
  kubelet = {
    inherit clusterDomain;
    clusterDNS =
      if cache && !retireLocalDNS
      then localDNSIPs
      else dnsIPs;
  };
  # The per-platform Docker archives need the same immutable Pod reference.
  references = lib.mapAttrs (_: image: "${image.imageName}:${image.finalImageTag}-${lib.removePrefix "sha256:" image.imageDigest}") package.images;
  images =
    lib.mapAttrs' (
      name: ref:
        lib.nameValuePair ref package.archives.${name}
    )
    references;

  rbac = "rbac.authorization.k8s.io";
  subject = kind: name: {
    inherit kind name;
    apiGroup = rbac;
  };
  users = map (subject "User") agentUsers;
  relocate = o:
    o
    // lib.optionalAttrs (o.metadata ? namespace) {
      metadata = o.metadata // {inherit namespace;};
    };
  objects = map relocate (cilium.operator.objects ++ release.objects);
  upstream = lib.partition (o: o.apiVersion == "${rbac}/v1") objects;
  grant = o: let
    name = o.metadata.name;
  in
    if o ? subjects
    then
      o
      // {
        subjects =
          if name == agentRole
          then users
          else if name == "cilium-config-agent"
          then users ++ map (subject "Group") agentGroups
          else map (s: s // {inherit namespace;}) o.subjects;
      }
    else if name == "cilium-operator"
    then
      o
      // {
        # The chart grants writes even with skipCRDCreation. Bootstrap owns the schemas.
        rules = lib.filter (r: r.verbs != []) (map (r:
          if lib.elem "apiextensions.k8s.io" r.apiGroups
          then r // {verbs = lib.intersectLists ["get" "list" "watch"] r.verbs;}
          else r)
        o.rules);
      }
    else o;
  # Keep the binding without subjects, so that a return to preissued users
  # reuses its pinned UID.
  grants = map grant upstream.right;
  service = ips: {
    clusterIP = lib.head ips;
    clusterIPs = ips;
    ipFamilies = stack;
    ipFamilyPolicy =
      if lib.length stack == 2
      then "RequireDualStack"
      else "SingleStack";
  };
  patch = o: lib.recursiveUpdate o (patches.${o.kind}.${o.metadata.name} or {});
  operatorConfig = {
    enable-ipv4 = lib.boolToString agent.enable-ipv4;
    enable-ipv6 = lib.boolToString agent.enable-ipv6;
    # With hostNetwork off, kubelet probes the Pod IP.
    operator-api-serve-addr = ":9234";
    set-cilium-node-taints = "false";
    remove-cilium-node-taints = "false";
    set-cilium-is-up-condition = "false";
    enable-policy-secrets-sync = "false";
  };
  corefile = template: let
    # A worker's resolver can be a loopback stub. In a DNS Pod that
    # address points back at CoreDNS itself.
    parts = builtins.match "(.*)    forward [.] /etc/resolv[.]conf [{][^}]*[}]\n(.*)" template;
    body =
      if upstreams == []
      then lib.concatStrings parts
      else lib.replaceStrings ["/etc/resolv.conf"] [(lib.concatStringsSep " " upstreams)] template;
  in
    assert lib.assertMsg (parts != null) "Check the updated CoreDNS forward stanza.";
      lib.replaceStrings ["__DNS__DOMAIN__"] [clusterDomain] body;
  adapt = o: let
    name = o.metadata.name;
    dns = name == "coredns";
    container = lib.head o.spec.template.spec.containers;
  in
    lib.recursiveUpdate o (
      if o.kind == "Service"
      then {spec = service dnsIPs;}
      else if o.kind == "ConfigMap"
      then {
        data =
          if dns
          then {
            Corefile = corefile o.data.Corefile;
          }
          else operatorConfig;
      }
      else if o.kind == "Deployment"
      then {
        spec = {
          replicas = 2;
          # New Pods wait for their image until the workers are deployed.
          strategy = lib.optionalAttrs dns {rollingUpdate.maxUnavailable = 0;};
          template.spec.containers = [
            (lib.recursiveUpdate container ({
                image = references.${name};
                imagePullPolicy = "Never";
              }
              // lib.optionalAttrs dns {resources.limits.memory = "170Mi";}))
          ];
        };
      }
      else {}
    );
  base =
    map adapt upstream.wrong
    ++ [
      # On a worker without node services, a drain evicts the next Pod without
      # waiting for the successor of the last one, unless a budget holds it.
      {
        apiVersion = "policy/v1";
        kind = "PodDisruptionBudget";
        metadata = {
          inherit namespace;
          name = "coredns";
        };
        spec = {
          maxUnavailable = 1;
          selector = dnsSelector "Deployment";
          unhealthyPodEvictionPolicy = "AlwaysAllow";
        };
      }
    ];
  find = kind: lib.findFirst (o: o.kind == kind && lib.elem o.metadata.name ["coredns" "kube-dns"]) (throw "Missing CoreDNS ${kind}") base;
  dnsSelector = kind: (patch (find kind)).spec.selector;
  # Both replicas can land on the first worker to join. Replace them
  # promptly after a failure, without evicting a worker's local cache.
  failover = o:
    if o.kind != "Deployment"
    then o
    else let
      faults = ["node.kubernetes.io/not-ready" "node.kubernetes.io/unreachable"];
      # Cilium's unqualified not-ready toleration also covers NoExecute.
      scheduling = lib.concatMap (t:
        if !lib.elem (t.key or "") faults
        then [t]
        else lib.optional (t.effect or "" != "NoExecute") (t // {effect = t.effect or "NoSchedule";}));
    in
      lib.recursiveUpdate o {
        spec.template.spec.tolerations =
          scheduling (o.spec.template.spec.tolerations or [])
          ++ map (key: {
            inherit key;
            operator = "Exists";
            effect = "NoExecute";
            tolerationSeconds = 30;
          })
          faults;
      };
  localName = "node-local-dns";
  metadata = {
    inherit namespace;
    name = localName;
  };
  labels."k8s-app" = localName;
  caches = [
    {
      inherit metadata;
      apiVersion = "v1";
      kind = "ConfigMap";
      data.Corefile = ''
        .:53 {
          errors
          health {
            lameduck 10s
          }
          ready
          cache {
            success 9984 30
            denial 9984 5
          }
          forward . ${lib.concatStringsSep " " dnsIPs} {
            force_tcp
          }
          loop
          reload
        }
      '';
    }
    {
      inherit metadata;
      apiVersion = "v1";
      kind = "Service";
      spec =
        service localDNSIPs
        // {ports = lib.filter (p: p.port == 53) (find "Service").spec.ports;}
        // (
          if retireLocalDNS
          then {
            selector = dnsSelector "Service";
            internalTrafficPolicy = "Cluster";
          }
          else {
            selector = labels;
            internalTrafficPolicy = "Local";
          }
        );
    }
    {
      inherit metadata;
      apiVersion = "apps/v1";
      kind = "DaemonSet";
      spec = {
        # A Local Service has no off-node fallback. Keep its old endpoint
        # while the worker imports the image and publishes the new endpoint.
        updateStrategy = {
          type = "RollingUpdate";
          rollingUpdate = {
            maxUnavailable = 0;
            maxSurge = 1;
          };
        };
        selector.matchLabels = labels;
        template = {
          metadata = {
            inherit labels;
            annotations."idr.io/daemon-maintenance" = "true";
          };
          spec = let
            pod = (find "Deployment").spec.template.spec;
          in {
            inherit (pod) dnsPolicy securityContext nodeSelector tolerations;
            # Check the new cache twice and let the old one answer during
            # endpoint propagation. A DaemonSet can miss the wakeup for
            # minReadySeconds when two Pods become ready close together.
            containers = [
              (lib.recursiveUpdate (lib.head pod.containers) {
                readinessProbe.successThreshold = 2;
              })
            ];
            priorityClassName = "system-node-critical";
            # Kubernetes keeps a withdrawn override of an omitted account.
            serviceAccountName = "default";
            automountServiceAccountToken = false;
            volumes = map (v: lib.recursiveUpdate v {configMap.name = localName;}) pod.volumes;
          };
        };
      };
    }
  ];
  # A retired cache leaves its Service, which then leads to CoreDNS: Pods and
  # guests keep the address that they started with.
  local = lib.filter (o: cache && (!retireLocalDNS || o.kind == "Service")) caches;
  patchable = map (o: "${o.kind}.${o.metadata.name}") (base ++ caches) ++ ["Namespace.${namespace}"];
  unknown = lib.subtractLists patchable (lib.concatLists (lib.mapAttrsToList (kind: named: map (name: "${kind}.${name}") (lib.attrNames named)) patches));
  patched = map (o: patch (failover o)) (base ++ local);
  config = (lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null patched).data;
  resources =
    map (
      o:
        if o.kind == "Deployment" && o.metadata.name == "cilium-operator"
        then lib.recursiveUpdate o {spec.template.metadata.annotations."idr.io/config" = builtins.hashString "sha256" (builtins.toJSON config);}
        else o
    )
    patched;
in
  assert lib.assertMsg (release.version == 1) "Run idr-update-packages kubernetes-addons.";
  assert lib.assertMsg (unknown == []) "The add-ons have no object ${lib.concatStringsSep ", " unknown} to patch. Choose from ${lib.concatStringsSep ", " patchable}.";
  assert lib.assertMsg (lib.length upstreams <= 15) "CoreDNS accepts at most 15 upstream resolver addresses.";
  assert lib.assertMsg (lib.all (ip: (isIPv4 ip || isIPv6 ip) && !(lib.elem ip (dnsIPs ++ localDNSIPs))) upstreams) "Use upstream resolver IP addresses outside the cluster DNS Services.";
  assert lib.assertMsg (dnsIPs != [] && lib.allUnique stack && (!cache || families localDNSIPs == stack) && lib.allUnique (dnsIPs ++ localDNSIPs)) "Supply distinct DNS Service IPs, one per family in cluster order, or [] for localDNSIPs to omit the cache.";
  assert lib.assertMsg (agentGroups != [] || agentUsers != []) "Declare an enrollment agent namespace or preissued Cilium users.";
  assert lib.assertMsg (!(lib.elem namespace ["default" "kube-system" "kube-public" "kube-node-lease" agentNamespace])) "Use a dedicated Kubernetes add-ons namespace."; {
    inherit resources images grants agentRole kubelet agent;
    # Agents publish an endpoint for every Pod, in the Pod's namespace. The
    # operator deletes those that an agent left behind.
    state.limitedWriters = map (writer:
      writer
      // {
        apiGroup = "cilium.io";
        resources = ["ciliumendpoints"];
      }) [
      {
        users = agentUsers;
        groups = agentGroups;
        operations = ["CREATE" "UPDATE" "DELETE"];
      }
      {
        users = ["system:serviceaccount:${namespace}:cilium-operator"];
        operations = ["DELETE"];
      }
    ];
    # A drain refuses the Pods of a DaemonSet that it does not manage. A
    # retired cache stays listed: its Pods can still run when the drain
    # controller deploys.
    managedDaemonSets = lib.optional cache "${namespace}/${localName}";
    worker.services = {
      containerd.idr.containerd.images."k8s.io" = images;
      kubelet.idr.kubelet.settings = kubelet;
      cilium.idr.cilium.settings = agent;
    };
    infrastructure = let
      workloads = lib.partition (o: lib.elem o.kind ["Deployment" "DaemonSet"]) resources;
      containersOf = o: let pod = o.spec.template.spec; in pod.containers ++ (pod.initContainers or []);
      containers = lib.concatMap containersOf workloads.right;
      # Kubernetes allows these fields only in the worker's user namespace.
      shared = o: let
        pod = o.spec.template.spec;
      in
        lib.any (field: pod.${field} or null == true) ["hostUsers" "hostNetwork" "hostPID" "hostIPC"]
        || lib.any (c: c.volumeDevices or [] != []) (containersOf o);
      hostUsers = lib.unique (map (o: {
        inherit (o.metadata) namespace;
        serviceAccount = o.spec.template.spec.serviceAccountName;
      }) (lib.filter shared workloads.right));
    in
      assert lib.assertMsg (lib.all (c: c.imagePullPolicy or null == "Never" && images ? ${c.image}) containers) "Keep add-on Pod images pinned to the offline archives with imagePullPolicy Never."; [
        {
          inherit hostUsers;
          resources = [
            (patch {
              apiVersion = "v1";
              kind = "Namespace";
              metadata = {
                name = namespace;
                labels."pod-security.kubernetes.io/enforce" = "baseline";
              };
            })
          ];
          files = map (file: "${crds}/${file.name}") cilium.crds;
        }
        {resources = grants ++ workloads.wrong;}
        {resources = workloads.right;}
      ];
  }
