{
  lib,
  idr-lib,
}: pkgs: {
  driver,
  namespace,
  secretNamespace,
  values,
  client,
  clients,
  secrets,
  snapshots,
  maintenance,
  selectWorkers,
  hostWorkers,
  images,
}: let
  package = import ./package.nix pkgs;
  rbd = driver == "rbd";
  root = "/var/lib/kubelet";
  driverName = values.driverName or "${driver}.csi.ceph.com";
  socket = "${root}/plugins/${driverName}";
  pluginSocket = values.pluginSocketFile or "csi.sock";
  shortSocket = path: builtins.stringLength path < 108;
  node = values.nodeplugin.fullnameOverride or "${namespace}-${values.nodeplugin.name or "nodeplugin"}";
  controller = values.provisioner.fullnameOverride or "${namespace}-${values.provisioner.name or "provisioner"}";
  account = role: fallback: values.serviceAccounts.${role}.name or fallback;
  nodeAccount = account "nodeplugin" node;
  controllerAccount = account "provisioner" controller;
  hostPaths =
    {
      socket-dir = socket;
      plugin-dir = "${root}/plugins";
      registration-dir = "${root}/plugins_registry";
      mountpoint-dir = "${root}/pods";
      host-dev = "/dev";
      host-sys = "/sys";
      host-mount = "/run/mount";
    }
    // lib.optionalAttrs (values.selinuxMount or false) {etc-selinux = "/etc/selinux";}
    // (
      if rbd
      then {ceph-logdir = settings.cephLogDirHostPath;}
      else {ceph-csi-mountinfo = "${socket}/mountinfo";}
    );
  # The drain controller labels the workers that import the driver's module.
  capabilities = lib.optional selectWorkers namespace;
  selector = lib.optionalAttrs selectWorkers {nodeSelector."idr.io.node-restriction.kubernetes.io/${namespace}" = "true";};
  disposable = lib.optionalAttrs maintenance {"idr.io/disposable-empty-dir" = "true";};
  metrics = {
    enabled = false;
    service.enabled = false;
  };
  settings =
    lib.recursiveUpdate {
      inherit driverName;
      kubeletDir = root;
      selinuxMount = false;
      cephLogDirHostPath = "${socket}/log";
      logLevel = 1;
      CSIDriver.fsGroupPolicy = "File";
      nodeplugin =
        {
          fullnameOverride = node;
          httpMetrics = metrics;
          podAnnotations = disposable // lib.optionalAttrs maintenance {"idr.io/daemon-maintenance" = "true";};
        }
        // selector;
      provisioner =
        {
          fullnameOverride = controller;
          # The sidecars elect a leader by hostname, which host network Pods
          # share with every worker on the machine.
          enableHostNetwork = false;
          deployController = false;
          httpMetrics = metrics;
          podAnnotations = disposable;
        }
        // selector;
      storageClass =
        lib.mergeAttrsList (map (role: {
          "${role}Secret" = "client";
          "${role}SecretNamespace" = secretNamespace;
        }) ["provisioner" "controllerExpand" "controllerPublish" "nodeStage"])
        // {reclaimPolicy = "Delete";} // lib.optionalAttrs (!rbd) {mounter = "kernel";};
      volumeSnapshotClass = {
        snapshotterSecret = "client";
        snapshotterSecretNamespace = secretNamespace;
      };
      volumeGroupSnapshotClass = {
        groupSnapshotterSecret = "client";
        groupSnapshotterSecretNamespace = secretNamespace;
      };
    }
    values;
  readAffinity = lib.any (x: x.readAffinity.enabled or false) ([values] ++ values.csiConfig or []);
  unused = lib.optional (!snapshots) "/csi-snapshotter:" ++ lib.optional (!hostWorkers) "/csi-node-driver-registrar:";
  archives = lib.filterAttrs (ref: _: !lib.any (image: lib.hasInfix image ref) unused) package.images // images;
  # Three CephX clients take turns in this order. A rotation switches to the
  # next one, whose key Ceph received with the previous rotation, so the
  # publisher may deploy before the storage role. It replaces the key of
  # the one after that, which has not been in use since the previous
  # rotation. Both hold only if the storage role and the publisher received
  # the previous rotation before the next one is made.
  slots = ["a" "b" "c"];
  # Every machine derives the same key from the generated secret.
  cephxKey = secret:
    idr-lib.secretFrom "${secret.source.identity}-cephx" {
      secrets.KEY = secret;
      exec = pkgs.writers.writeNu "cephx-key" (builtins.readFile ./cephx-key.nu);
    };
  # A client with one generated secret in place of its three keys. IDR's key
  # rotation keeps the replaced key for `retainFor`, and rotates again only
  # after that. The mounted volumes have to move to the next client by then.
  generated = c: let
    entity = slot: "${c.name}-${slot}";
    login =
      idr-lib.rotatingLogin {
        names = map entity slots;
        inherit (c) retainFor;
      }
      c.key;
  in {
    inherit (c) name;
    keys = lib.genAttrs slots (slot: cephxKey login.passwords.${entity slot});
    current = lib.removePrefix "${c.name}-" login.user;
  };
  rotatingClients = lib.mapAttrs (_: c:
    if c.key != null
    then generated c
    else c) (clients // lib.optionalAttrs (client != null) {inherit client;});
  validClient = name: c:
    lib.attrNames c.keys
    == slots
    && c.current != null
    && !(lib.any (field: (secrets.${name} or {}) ? ${field}) ["userID" "userKey" "adminID" "adminKey"]);
  keySecrets =
    secrets
    // lib.mapAttrs (name: c:
      (secrets.${name} or {})
      // {
        userID = "${c.name}-${c.current}";
        userKey = c.keys.${c.current};
      })
    rotatingClients;
  # Other machines read the keys: those of Ceph and the publisher's.
  # Each operation can have its own capabilities in the storage role.
  cephClientsFor = name: common: let
    c = rotatingClients.${name} or (throw "Ceph CSI has no rotating client for Secret ${name}.");
  in
    lib.genAttrs' slots (slot: lib.nameValuePair "${c.name}-${slot}" (common // {key = idr-lib.secretSourceOf c.keys.${slot};}));
  # File references live exclusively in kubernetes-state. Only the public
  # Ceph identities may be literals in the Secret data.
  resource = name: data:
    assert lib.assertMsg (lib.all (key: lib.elem key ["userID" "adminID"] || idr-lib.types.settingsSecret.check data.${key}) (lib.attrNames data))
    "Ceph CSI Secret ${name} needs file secrets for its keys."; {
      apiVersion = "v1";
      kind = "Secret";
      metadata = {inherit name;};
      stringData = idr-lib.mapSettingsSecrets idr-lib.secretSourceOf data;
    };
  controllerUser = name: "system:serviceaccount:${namespace}:${name}";
  # How a node program reaches the API with a worker's kubelet credentials.
  endpoint = credentials: let
    inherit (credentials) api;
    url = builtins.match "(https://([^/:]+|\\[[^]]+])(:[0-9]+)?)(/.*)?" api.server;
  in {
    server = builtins.elemAt url 0;
    prefix = lib.removeSuffix "/" (toString (builtins.elemAt url 3));
    tlsServerName = api.tlsServerName or null;
    caFile = "${api.caFile}";
  };
  stage = settings.storageClass.nodeStageSecret;
  grant = resourceNames: [
    {
      apiGroups = [""];
      resources = ["secrets"];
      verbs = ["get"];
      inherit resourceNames;
    }
  ];
  # The node plugin only runs on workers without their own user namespace.
  hostUsers = map (serviceAccount: {inherit namespace serviceAccount;}) (
    lib.optional hostWorkers nodeAccount ++ lib.optional settings.provisioner.enableHostNetwork controllerAccount
  );
  # Baseline forbids the node plugin's privileges and the host network.
  podSecurity =
    if hostWorkers || settings.provisioner.enableHostNetwork
    then "privileged"
    else "baseline";
  policy = {
    kind = "csi";
    serviceAccount = nodeAccount;
    driver = driverName;
    inherit hostPaths;
  };
  # containerd-images accepts only one definition per reference. Deduplicate
  # the same archive across drivers, keeping conflicts between archives.
  preloaded =
    lib.mapAttrsToList (ref: archive: {
      key = "ceph-csi-${ref}-${archive}";
      config.services.containerd.idr.containerd.images."k8s.io".${ref} = archive;
    })
    archives;
  public = x:
    if lib.isList x
    then lib.all public x
    else if lib.isAttrs x
    then !(x ? sopsFile || x ? outPath || idr-lib.isSecret x || (x.kind or null) == "Secret") && lib.all public (lib.attrValues x)
    else true;
  waves = ["00-${namespace}.json" "10-${namespace}.yaml" "20-${namespace}.yaml"];
  objects =
    pkgs.runCommand "ceph-csi-${namespace}-chart.json" {
      nativeBuildInputs = [pkgs.kubernetes-helm pkgs.yq-go pkgs.jq];
    } ''
      jq '.settings' ${inputs} > values.json
      helm template ${namespace} ${package}/${driver}.tgz -n ${namespace} -f values.json > chart.yaml
      yq -o=json '.' chart.yaml > "$out"
    '';
  # What the chart tells its node plugin, for workers whose driver runs on
  # the host.
  hostNode =
    pkgs.runCommand "ceph-csi-${namespace}-node" {
      nativeBuildInputs = [pkgs.jq];
    } ''
      jq -es --slurpfile cfg ${inputs} -f ${./node.jq} ${objects} > node.json
      mkdir -p "$out"/{ceph,config,kms}
      jq '.arguments' node.json > "$out/arguments.json"
      jq -c '.files[]' node.json | while IFS= read -r file; do
        jq -jn --argjson file "$file" '$file.text' > "$out/$(jq -rn --argjson file "$file" '$file.path')"
      done
    '';
  # How the workers ask Ceph whether it accepts a stage Secret's clients, as
  # the chart's node plugin reaches it.
  ceph = {
    program = lib.getExe' package.ceph "rados";
    conf = "${hostNode}/ceph/ceph.conf";
    clusters = "${hostNode}/config/config.json";
  };
  operator =
    pkgs.runCommand "ceph-csi-${namespace}" {
      nativeBuildInputs = [pkgs.yq-go pkgs.jq];
    } ''
      mkdir "$out"
      jq -n --arg name ${namespace} --arg level ${podSecurity} '{apiVersion:"v1",kind:"Namespace",metadata:{name:$name,labels:{"pod-security.kubernetes.io/enforce":$level}}}' > "$out/00-${namespace}.json"
      jq -es --slurpfile cfg ${inputs} -f ${./render.jq} ${objects} > rendered
      jq -c '.items[] | select(.kind != "Deployment" and .kind != "DaemonSet")' rendered | yq -p=json -o=yaml '.' > "$out/10-${namespace}.yaml"
      jq -c '.items[] | select(.kind == "Deployment" or .kind == "DaemonSet")' rendered | yq -p=json -o=yaml '.' > "$out/20-${namespace}.yaml"
    '';
  inputs = pkgs.writeText "ceph-csi-inputs.json" (builtins.toJSON {
    inherit namespace node controller nodeAccount controllerAccount hostPaths maintenance snapshots hostWorkers;
    images = lib.attrNames archives;
    inherit settings;
  });
in
  assert lib.assertMsg (namespace != secretNamespace) "Choose a separate credential namespace for the Ceph CSI driver ${namespace}.";
  assert lib.assertMsg (!(values ? secret) && public values) "Use secrets for Ceph CSI keys. Helm values must be public.";
  assert lib.assertMsg (client == null || !(clients ? client)) "Use either client or clients.client for the Ceph CSI client Secret.";
  assert lib.assertMsg (lib.all (name: validClient name rotatingClients.${name}) (lib.attrNames rotatingClients)) "A Ceph CSI client needs either key, a generated secret, or keys a, b and c and the current one of them. Do not set the same Secret's CephX credentials in secrets.";
  assert lib.assertMsg (lib.all (class: !(class.create or false) || (class.clusterID or "") != "") [settings.storageClass (values.volumeSnapshotClass or {}) (values.volumeGroupSnapshotClass or {})]) "Set a clusterID on every class created by Ceph CSI.";
  assert lib.assertMsg (
    settings.kubeletDir
    == root
    && builtins.match "[a-z0-9]([-a-z0-9.]*[a-z0-9])?" driverName != null
    && !(lib.hasInfix "/" pluginSocket)
    && shortSocket "${socket}/${pluginSocket}"
    && shortSocket "${root}/plugins_registry/${driverName}-reg.sock"
    && shortSocket "/csi/${values.provisionerSocketFile or "csi-provisioner.sock"}"
  ) "Use the worker's /var/lib/kubelet view, a DNS driver name and short CSI socket filenames."; {
    infrastructure = lib.imap0 (index: file:
      {files = ["${operator}/${file}"];}
      // lib.optionalAttrs (index == 0) {inherit hostUsers;})
    waves;
    inherit capabilities cephClientsFor;
    cephClients = cephClientsFor "client";
    managedInfrastructure = lib.optionalAttrs (maintenance && hostWorkers) {"${namespace}/${node}" = policy;};
    worker = {
      config,
      options,
      ...
    }: let
      name = config.systemd.unitName;
      isolated = (config.idr.kubernetes-node.isolation or "host") == "userNamespace";
      kubelet = config.services.kubelet.idr.kubelet;
      rotating = "${kubelet.paths.certDir}/kubelet-client-current.pem";
      preissued = kubelet.credentials.mode == "preissued";
      reports = "idr-ceph-csi-${name}";
      metrics = "/run/${reports}/${namespace}.prom";
      alerts = import ./alerts.nix {
        inherit lib;
        source = name;
        logged = false;
      };
      outdated = pkgs.writeText "csi-outdated-${namespace}.json" (builtins.toJSON (endpoint kubelet.credentials
        // {
          driver = driverName;
          kubelet = "${config.services.kubelet.systemd.unitName}.service";
          inherit root;
          identityFile =
            if kubelet.identityFile != null
            then kubelet.identityFile
            else
              pkgs.writeText "csi-node-identity.json" (builtins.toJSON {
                version = 1;
                inherit (kubelet) nodeName;
              });
          certFile =
            if preissued
            then "${kubelet.credentials.api.client.cert.path}"
            else rotating;
          keyFile =
            if preissued
            then "${kubelet.credentials.api.client.certKey.path}"
            else rotating;
          nsenter = lib.getExe' pkgs.util-linux "nsenter";
          inherit ceph metrics;
        }));
      mounts =
        if rbd
        then "rbd"
        else if isolated
        then "${config.services.${namespace}.systemd.unitName}-driver.service"
        else "${config.services.kubelet.systemd.unitName}.service";
    in {
      imports =
        preloaded
        ++ [
          ./worker-options.nix
          {
            # The drivers of a worker share the unit.
            key = "ceph-csi-restage";
            # The host check enters kubelet's mount and network namespaces
            # to compare mounted clients with their Secrets and check Ceph.
            # An isolated worker reads its driver's local records instead.
            config.systemd.services = lib.mkIf (!isolated && (config.idr.kubernetes-drain.rolling.enable or false)) {
              restage.serviceConfig = {
                CapabilityBoundingSet = ["CAP_SYS_ADMIN" "CAP_SYS_CHROOT"];
                RestrictNamespaces = "mnt net";
                RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK"];
                SystemCallFilter = idr-lib.hardening.systemCallFilter ++ ["setns"];
                RuntimeDirectory = reports;
                RuntimeDirectoryPreserve = true;
                RuntimeDirectoryMode = "0700";
              };
            };
          }
        ]
        ++ lib.optional rbd (import ./raw-block/worker.nix {inherit pkgs driverName;});
      assertions = [
        {
          assertion = hostWorkers || isolated;
          message = "Worker ${name} has isolation = \"host\" and needs the node plugin of ${namespace}. Leave hostWorkers at true in its Ceph CSI declaration. To give the worker its own user namespace, deploy that change first and set hostWorkers = false in a later deployment.";
        }
      ];
      idr =
        {
          kubernetes-ceph-csi.installed.${namespace} = {
            kernelModule =
              if rbd
              then "rbd"
              else "ceph";
            check = pkgs.runCommand "csi-check-${namespace}" {nativeBuildInputs = [pkgs.makeBinaryWrapper];} ''
              makeBinaryWrapper ${lib.getExe package.host} "$out" --add-flags "unused ${mounts}"
            '';
          };
        }
        // lib.optionalAttrs (options ? idr.telemetry) {
          telemetry = lib.mkIf (!isolated) {
            metrics."${namespace}-volumes" = {
              format = "prometheus";
              file = metrics;
            };
            # The drivers of a worker share the rule. Rulers expect a group alike
            # from every machine, and a worker of the same name may lack them.
            alerts.ceph-csi.rules.IdrCsiKeyReplaced = lib.mapAttrsRecursive (_: lib.mkDefault) alerts.rules.IdrCsiKeyReplaced;
          };
        }
        // lib.optionalAttrs (options ? idr.kubernetes-drain) {
          kubernetes-drain = {
            releaseChecks = lib.mkIf isolated [
              config.services.${namespace}.idr.ceph-csi-node.drained
            ];
            restageChecks = [
              (
                if isolated
                then config.services.${namespace}.idr.ceph-csi-node.outdated
                else [(lib.getExe package.host) "outdated-host" "${outdated}"]
              )
            ];
            # Static, so that no passing fault takes the driver off the worker.
            capabilities = lib.genAttrs capabilities (_: [(lib.getExe' pkgs.coreutils "echo") "true"]);
          };
        };
      services.${namespace} = lib.mkIf isolated {
        imports = [
          (import ./host-service.nix {
              inherit pkgs package driverName hostNode endpoint ceph readAffinity rbd;
              inherit (idr-lib) hardening;
              inherit (settings.CSIDriver) fsGroupPolicy;
            }
            config)
        ];
      };
    };
    # The provisioner's sidecars record the progress of a resize on the claim,
    # and of a provisioning or a clone.
    state.limitedWriters = [
      {
        users = [(controllerUser controllerAccount)];
        apiGroup = "";
        resources = ["persistentvolumeclaims" "persistentvolumeclaims/status"];
        operations = ["UPDATE"];
      }
    ];
    state.namespaces.${secretNamespace} = {
      resources = lib.mapAttrsToList resource keySecrets;
      controllers =
        lib.optionalAttrs (keySecrets != {}) {
          ${controllerUser controllerAccount} = grant (lib.attrNames keySecrets);
        }
        // lib.optionalAttrs (rbd && hostWorkers && nodeAccount != controllerAccount && settings.storageClass.nodeStageSecretNamespace == secretNamespace && keySecrets ? ${stage}) {
          # The RBD healer reads the PV's stage Secret itself.
          ${controllerUser nodeAccount} = grant [stage];
        };
    };
  }
