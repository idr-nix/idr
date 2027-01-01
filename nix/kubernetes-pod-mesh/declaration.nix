# One declaration of the Pods on the mesh, for the workers that attach them,
# the gateways they reach and the cluster that authorizes them.
{
  idr-lib,
  pkgs,
  # Evaluates the same declaration with the packages of another system.
  evaluateFor,
}: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  names = import ./names.nix;
  cfg = config;
  clientOf = import ./client.nix {inherit lib idr-lib pkgs;};
  generationOf = import ./credential.nix {inherit lib;};
  retained = source: (source.previousOf or null) != null || lib.any retained (idr-lib.secretInputs source);
  hash = value: builtins.substring 0 32 (builtins.hashString "sha256" (builtins.toJSON value));
  label = types.strMatching "[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?";
  short = types.strMatching "[a-z0-9]([-a-z0-9]{0,38}[a-z0-9])?";
  prefix = types.strMatching "fd[0-9a-f]{2}(:[0-9a-f]{4}){2}";
  opt = type: description: mkOption {inherit type description;};
  def = type: default: description: mkOption {inherit type default description;};
  output = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
  internal = option: option // {internal = true;};

  reload = coordinated: {
    signal = def (types.enum (lib.attrNames names.signals)) "SIGHUP" "Signal for the main process of each selected container.";
    check = def (types.listOf types.nonEmptyStr) [] "Command and arguments that run in the selected container after the signal, again and again until one exits with 0. Without it, a delivered signal counts as success.";
    timeoutSeconds = def (types.ints.between 1 3600) 60 "Time for the check to succeed.";
    onFailure = def (types.enum ["serve" "unready"]) "serve" "Whether a Pod that fails its check keeps receiving requests while its other checks pass, or becomes unready on the mesh.";
    coordinated = def types.bool coordinated "Reload one Pod at a time across all workers and stop at the first failure. Otherwise each worker reloads its Pods on its own.";
  };
  credential = {
    name,
    config,
    ...
  }: {
    options = {
      source = def (types.nullOr idr-lib.types.secretSource) null "Secret source that each worker reads and projects into the selected containers. The gateway reads the same source.";
      secret =
        def (types.nullOr (types.submodule {
          options = {
            name = opt types.nonEmptyStr "Name of the Secret in the Pod's namespace.";
            key = opt types.nonEmptyStr "Key of the Secret that holds the credential.";
          };
        }))
        null "Native Kubernetes Secret in place of `source`. The Pod mounts it itself, as a whole volume without subPath. The worker follows the mounted file for `onChange`.";
      file = def (types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,127}") name "File name of a projected credential below the binding's `mountPath`.";
      generation = mkOption {
        type = types.strMatching "[A-Za-z0-9._-]{0,128}";
        default =
          if config.source != null
          then generationOf config.source
          else "";
        apply = generation:
          if config.source == null
          then generation
          else if retained config.source
          then throw "A Pod credential cannot use previousOf, which changes outside a deployment. Give the previous value to the server that accepts it."
          else if generation == ""
          then throw "Give projected Pod credential ${name} a nonempty generation. Only Kubernetes Secrets get their version at runtime."
          else generation;
        defaultText = lib.literalMD "Derived from the encrypted source, or empty for a Secret, whose version or `idr.io/credential-generation` annotation tells. A source with a runtime `path` has no default.";
        description = "Public identifier of the credential's content. Set it when the source is a runtime file, and change it with the file: running Pods take up only a new generation.";
      };
      onChange = def (types.enum ["none" "reload" "replace"]) "none" "What a running Pod does after a change besides receiving the file: nothing, a signal to the selected containers, or replacement through the safe eviction of worker maintenance.";
      reload = reload true;
    };
  };

  template = {
    name,
    config,
    ...
  }: let
    client = clientOf {
      inherit name;
      inherit (config) ipv6Prefix restrictedEgress;
      modules = [config.declaration];
    };
  in {
    options = {
      declaration = mkOption {
        type = types.deferredModule;
        description = "Mesh settings as of an ordinary service: `idr.mesh.id`, its peers with their PSK sources and inbound ports, and the client modules of gateways. It describes the Pods and never becomes a unit.";
      };
      ipv6Prefix = mkOption {
        type = prefix;
        default = cfg.ipv6Prefix;
        defaultText = lib.literalMD "the declaration's `ipv6Prefix`";
        description = "Prefix of the template's mesh cluster.";
      };
      shared = def types.bool false "Let bindings of several namespaces use this service ID. All instance names then start with the namespace.";
      required = def types.bool true "Start containers only once the worker has registered the Pod on the mesh. With false, they start after the local setup and authorization.";
      readinessGate = mkOption {
        type = types.bool;
        default = config.required;
        defaultText = lib.literalExpression "required";
        description = "Keep a Pod unready in Kubernetes while it is not ready on the mesh.";
      };
      dns = def types.bool true "Resolve mesh names in the Pod, besides the cluster's. Set to false for Pods with name servers of their own.";
      drainSeconds = def (types.ints.between 0 3600) 0 "Seconds between the announcement that a Pod leaves and SIGTERM, for containers without a preStop hook of their own.";
      onBindingChange = def (types.enum ["replace" "none"]) "replace" "Whether Pods created under an earlier binding are replaced. Withdrawn access ends at once in either case.";
      onAddressChange = def (types.enum ["none" "replace"]) "none" "Whether a Pod is replaced after its mesh address changed.";
      restrictedEgress = def types.bool false "Confirms that these Pods cannot reach external destinations directly. Workers with uplink routes refuse the template. An Envoy forward proxy grant needs it: the mesh does not control the Pod's primary network.";
      detailedMetrics = def types.bool false "Export metrics of each Pod as well as totals.";
      credentials = mkOption {
        type = types.attrsOf (types.submodule credential);
        default = {};
        description = "Application credentials that a binding may give to containers.";
      };
      imperative = {
        namespaces = def (types.listOf label) [] "Namespaces whose administrators may bind their own ServiceAccounts to this template with a PodMeshBinding.";
        credentials = def (types.listOf short) [] "Credentials that those bindings may request.";
      };
      trust = {
        enable = def types.bool false "Let this template's gateways decrypt HTTPS, such as an Envoy forward proxy with `tls`, and trust their certificate authorities in the `trustContainers` of each binding.";
        onChange = def (types.enum ["replace" "reload" "reread"]) "replace" "How running containers come to trust a new authority before the gateway uses it alone: by a safe replacement of the Pod, by a reload whose check proves it, or, with `reread`, not at all because the application reads the bundle anew for each connection.";
        reload = reload false;
      };
      service = internal (output types.raw "The evaluated declaration.") // {internal = false;};
      generation = output types.str "Identifier of what a worker must implement for this template.";
      client = internal (output types.raw "Mesh policy and assertions of the declaration.");
    };
    config = {
      inherit client;
      inherit (client) service;
      # A change replaces the running Pods, and their successors wait for a
      # worker that implements it. Workers apply peers and firewalls to
      # running Pods, so these are not a part.
      generation = hash {
        version = 2;
        inherit (config) ipv6Prefix shared required readinessGate dns;
        resolver = cfg.dns;
        inherit (client.policy) id etcd;
        trust = config.trust.enable;
        credentials = lib.mapAttrs (_: c: {inherit (c) file secret;}) config.credentials;
      };
    };
  };

  binding = {
    options = {
      template = opt types.str "Template that the Pods of this ServiceAccount use.";
      namespace = opt label "Kubernetes namespace of the Pods.";
      namespaceUID = def (types.nullOr types.nonEmptyStr) null "UID of a namespace that another tool manages. By default bootstrap enters the UID of the namespace it created.";
      serviceAccount = opt (types.strMatching "[a-z0-9]([-a-z0-9.]{0,186}[a-z0-9])?") "Name of the ServiceAccount. The application creates it.";
      containers = def (types.listOf label) [] "Containers and init containers that see the mesh view at `/run/idr-mesh`, with the Pod's address.";
      trustContainers = def (types.listOf label) [] "Containers and init containers that trust the certificate authorities of the template's gateways, as HTTPS inspection needs. They see the view at `/run/idr-mesh` with the public certificates.";
      rawNetworkContainers = def (types.listOf label) [] "Containers and init containers that may keep NET_RAW when they request it. Such a container can bypass the whole Pod's mesh firewall and read its traffic. Pod Security of the namespace must allow the capability as well.";
      credentials = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            containers = opt (types.nonEmptyListOf label) "Containers that receive the credential and its reload.";
            mountPath = def (types.nullOr (types.strMatching "/[^:]{1,255}")) null "Directory of the projected file. Omit it for a native Secret.";
          };
        });
        default = {};
        description = "Credentials of the template that these Pods receive.";
      };
      writers =
        def (types.nullOr (types.submodule {
          options = {
            users = def (types.listOf types.nonEmptyStr) [] "Kubernetes usernames.";
            groups = def (types.listOf types.nonEmptyStr) [] "Kubernetes groups.";
          };
        }))
        null "Who may deploy with this ServiceAccount. By default the namespace's RBAC decides.";
      controllers = def (types.listOf types.nonEmptyStr) [] "Usernames of custom controllers that create Pods with this ServiceAccount, besides those of Kubernetes.";
      wait = def (types.either types.bool (types.enum ["auto"])) "auto" "Whether a deployment waits until changed Pods are replaced. `auto` waits when every affected Pod terminates within 60 seconds.";
    };
  };

  templates = cfg.templates;
  bindings = lib.attrValues cfg.bindings;
  # Kubernetes writes such values in upper camel case.
  upper = value: lib.toUpper (builtins.substring 0 1 value) + builtins.substring 1 (-1) value;
  delivery = c:
    if c.source != null
    then "Projection"
    else "Secret";

  admission = import ./admission.nix {
    inherit lib;
    inherit (cfg) installer dns scheduleCapacity;
    inherit (cfg) maintenance;
    inherit namespaces;
    controller = cfg.controllerUser;
  };
  templateObjects =
    lib.mapAttrsToList (name: t: {
      inherit (names) apiVersion;
      kind = "PodMeshTemplate";
      metadata = {inherit name;};
      spec =
        {
          admission = admission.digest;
          inherit (t) generation shared required readinessGate drainSeconds;
          trust = t.trust.enable;
          serviceID = t.client.policy.id;
          # What admission writes into each Pod.
          resolver = "${cfg.dns.address} ${cfg.dns.clusterDomain}";
          dns =
            if t.dns
            then "Mesh"
            else "None";
          onBindingChange = upper t.onBindingChange;
          onAddressChange = upper t.onAddressChange;
          credentials =
            lib.mapAttrs (_: c: {
              inherit (c) generation;
              delivery = delivery c;
              onChange = upper c.onChange;
              coordinated = c.onChange == "reload" && c.reload.coordinated;
              inherit (c.reload) timeoutSeconds;
            })
            t.credentials
            // lib.optionalAttrs t.trust.enable {
              ${names.trust} = {
                # Workers tell which authorities arrived and which a container read.
                generation = "";
                delivery = "Trust";
                onChange =
                  if t.trust.onChange == "reread"
                  then "None"
                  else upper t.trust.onChange;
                coordinated = t.trust.onChange == "reload" && t.trust.reload.coordinated;
                inherit (t.trust.reload) timeoutSeconds;
              };
            };
        }
        // lib.optionalAttrs (t.imperative.namespaces != []) {inherit (t) imperative;};
    })
    templates;
  bindingObjects =
    map (b: {
      inherit (names) apiVersion;
      kind = "PodMeshBinding";
      metadata = {
        name = "${b.namespace}.${b.serviceAccount}";
        labels.${names.namespace} = b.namespace;
      };
      spec =
        {
          inherit (b) namespace template containers trustContainers rawNetworkContainers controllers;
          namespaceUID =
            if b.namespaceUID != null
            then b.namespaceUID
            else {__idrNamespaceUID = b.namespace;};
          serviceAccountName = b.serviceAccount;
          credentials = lib.mapAttrs (_: c: {inherit (c) containers;} // lib.optionalAttrs (c.mountPath != null) {inherit (c) mountPath;}) b.credentials;
          wait =
            if b.wait == "auto"
            then "Auto"
            else if b.wait
            then "Always"
            else "Never";
        }
        // lib.optionalAttrs (b.writers != null) {inherit (b) writers;};
    })
    bindings;
  # The controller waits for exactly this declaration, and a repeated
  # deployment of it retries what failed.
  declarationId = hash {inherit templateObjects bindingObjects;};
  declared = map (o: lib.recursiveUpdate o {metadata.annotations.${names.declaration} = declarationId;});

  namespaces = lib.unique (map (b: b.namespace) bindings ++ lib.concatMap (t: t.imperative.namespaces) (lib.attrValues templates));
  rbac = "rbac.authorization.k8s.io";
  rule = apiGroups: resources: verbs: {inherit apiGroups resources verbs;};
  grant = kind: metadata: rules: subject: [
    {
      apiVersion = "${rbac}/v1";
      inherit kind;
      inherit metadata rules;
    }
    {
      apiVersion = "${rbac}/v1";
      kind = "${kind}Binding";
      inherit metadata;
      roleRef = {
        apiGroup = rbac;
        inherit kind;
        inherit (metadata) name;
      };
      subjects = [(subject // {apiGroup = rbac;})];
    }
  ];
  controllerSubject = {
    kind = "User";
    name = cfg.controllerUser;
  };
  # Workers compare the UID of a bound namespace with the live one. An empty
  # list of names would mean every namespace.
  namespaceRules = lib.optional (namespaces != []) ((rule [""] ["namespaces"] ["get"]) // {resourceNames = namespaces;});
  kinds = ["podmeshbindings" "podmeshtemplates"];
  read = ["get" "list" "watch"];

  usable = b: templates ? ${b.template};
  assertions =
    lib.concatLists (lib.mapAttrsToList (name: t:
      t.client.assertions
      ++ [
        {
          assertion = short.check name;
          message = "Name the Pod mesh template ${name} with at most 40 lowercase letters, digits and hyphens.";
        }
        {
          assertion = lib.all short.check (lib.attrNames t.credentials) && !(t.credentials ? trust);
          message = "Name the credentials of Pod mesh template ${name} with at most 40 lowercase letters, digits and hyphens, other than trust.";
        }
        {
          assertion = lib.all (c: (c.source != null) != (c.secret != null)) (lib.attrValues t.credentials);
          message = "Each credential of Pod mesh template ${name} needs either a source or a secret.";
        }
        {
          assertion = t.trust.enable == lib.any (peer: peer.trust != []) (lib.attrValues t.client.policy.peers);
          message = "Set trust.enable in Pod mesh template ${name} exactly when a gateway decrypts its HTTPS. A forward proxy grant does so unless it has tls = false.";
        }
        {
          assertion = t.trust.onChange != "reload" || t.trust.reload.check != [];
          message = "trust.reload of Pod mesh template ${name} needs a check that fails until the application trusts the new authority. A signal alone proves nothing.";
        }
        {
          assertion = lib.all (c: t.credentials ? ${c}) t.imperative.credentials;
          message = "imperative.credentials of Pod mesh template ${name} lists an undeclared credential.";
        }
        {
          assertion = t.shared || lib.length (lib.unique (map (b: b.namespace) (lib.filter (b: b.template == name) bindings) ++ t.imperative.namespaces)) <= 1;
          message = "Bindings of several namespaces use Pod mesh template ${name}. Set shared = true, or give each namespace a service ID of its own.";
        }
      ])
    templates)
    ++ [
      {
        assertion = let ids = map (t: "${t.ipv6Prefix}:${t.client.policy.id}") (lib.attrValues templates); in lib.allUnique ids;
        message = "Each Pod mesh template needs a service ID of its own.";
      }
      {
        assertion = lib.allUnique (map (b: "${b.namespace}.${b.serviceAccount}") bindings);
        message = "Declare one Pod mesh binding per ServiceAccount.";
      }
      {
        assertion = cfg.controllerUser != cfg.installer && !(lib.elem cfg.controllerUser cfg.maintenance);
        message = "Give bootstrap, the Pod mesh controller and worker maintenance users of their own.";
      }
    ]
    ++ lib.concatLists (lib.mapAttrsToList (name: b: [
        {
          assertion = usable b;
          message = "Pod mesh binding ${name} refers to the undeclared template ${b.template}.";
        }
        {
          assertion =
            !usable b
            || lib.all lib.id (lib.mapAttrsToList (c: grant: let
              declared = templates.${b.template}.credentials.${c} or null;
            in
              declared != null && (grant.mountPath != null) == (declared.source != null))
            b.credentials);
          message = "The credentials of Pod mesh binding ${name} must be declared in its template, with a mountPath for a projected one and none for a native Secret.";
        }
        {
          assertion = !usable b || (b.trustContainers != []) == templates.${b.template}.trust.enable;
          message = "Pod mesh binding ${name} needs trustContainers exactly when its template ${b.template} has trust.enable.";
        }
        {
          assertion = let
            directories = [names.view] ++ lib.filter (p: p != null) (map (c: c.mountPath) (lib.attrValues b.credentials));
          in
            lib.allUnique directories
            # Nothing can be mounted inside a read-only volume.
            && !lib.any (outer: lib.any (lib.hasPrefix "${outer}/") directories) directories
            && lib.all lib.allUnique ([b.containers b.trustContainers b.rawNetworkContainers] ++ map (c: c.containers) (lib.attrValues b.credentials));
          message = "Give each credential of Pod mesh binding ${name} a directory of its own, neither inside another's nor inside ${names.view}, and list each container once.";
        }
      ])
      cfg.bindings);
  failed = map (a: a.message) (lib.filter (a: !a.assertion) assertions);
  checked = value:
    if failed == []
    then value
    else throw (lib.concatStringsSep "\n" failed);

  # Modules in a template can build programs that derive a secret. The reader
  # runs them, so a worker takes the secret sources from `local`, the
  # declaration with its own packages.
  workerWith = local:
    checked {
      version = 1;
      inherit (cfg) dns scheduleCapacity;
      templates =
        lib.mapAttrs (name: t: {
          inherit (t) generation ipv6Prefix shared required readinessGate detailedMetrics restrictedEgress;
          trust =
            if t.trust.enable
            then {
              onChange = upper t.trust.onChange;
              reload = t.trust.reload // {onFailure = upper t.trust.reload.onFailure;};
            }
            else null;
          dns = t.dns;
          capability = names.capability name;
          mesh = local.templates.${name}.client.policy;
          credentials =
            lib.mapAttrs (credential: c: {
              inherit (c) generation file secret;
              inherit (local.templates.${name}.credentials.${credential}) source;
              delivery = delivery c;
              onChange = upper c.onChange;
              reload = c.reload // {onFailure = upper c.reload.onFailure;};
            })
            t.credentials;
        })
        templates;
    };
  workerModuleFor = offered: {systemdPackage, ...}: let
    inherit (systemdPackage.stdenv.hostPlatform) system;
    worker = workerWith (
      if system == pkgs.stdenv.hostPlatform.system
      then cfg
      else evaluateFor system
    );
  in {
    idr = {
      kubernetes-node.podMesh = worker // {templates = lib.getAttrs offered worker.templates;};
      # Gateways of other projects read some of the same files.
      secrets-recipients = lib.concatMap (name: templates.${name}.service.idr.secrets-recipients) offered;
    };
  };
in {
  options = {
    ipv6Prefix = opt prefix "IPv6 /48 prefix of the mesh that the Pods join, as in the workers' `idr.mesh.etcd`.";
    installer = opt types.nonEmptyStr "Kubernetes username of bootstrap, which alone may change the declared bindings.";
    controllerUser = opt types.nonEmptyStr "Kubernetes username of the binding controller.";
    maintenance = def (types.listOf types.nonEmptyStr) [] "Kubernetes usernames that preview a Pod's replacement, as the worker drain controller does.";
    dns = {
      address = def types.nonEmptyStr "127.0.0.53" "Loopback address inside each attached Pod at which its worker answers DNS.";
      clusterDomain = def types.nonEmptyStr "cluster.local" "DNS domain of the Kubernetes cluster.";
    };
    scheduleCapacity = def types.bool false "Count attachments as the resource `idr.io/pod-mesh`, for workers with fewer mesh slots than Pods. All workers must offer it first.";
    templates = mkOption {
      type = types.attrsOf (types.submodule template);
      default = {};
      description = "Mesh services whose instances are Pods.";
    };
    bindings = mkOption {
      type = types.attrsOf (types.submodule binding);
      default = {};
      description = "ServiceAccounts whose Pods join a template's service.";
    };
    id = output types.str "Identifier of this declaration.";
    worker = internal (output types.raw "Settings of a worker of the controller's system that offers every template.");
    workerModule = output types.deferredModule "Module for a Kubernetes worker service that offers every template.";
    workerModuleFor = output (types.functionTo types.deferredModule) "Function from a list of template names to the module of a worker that offers only these, and reads only their secrets.";
    expected = internal (output types.raw "What a deployment of the controller waits for.");
    infrastructure = output (types.listOf types.raw) "Waves for `idr.kubernetes-bootstrap.infrastructure`.";
    inventories = output (types.attrsOf types.raw) "Complete sets of objects for `idr.kubernetes-bootstrap.inventories`.";
    capabilities = output (types.listOf types.str) "Worker capabilities for `idr.kubernetes-drain-controller.capabilities`.";
    requesters = output (types.attrsOf types.str) "Who may ask for safe replacements, for `idr.kubernetes-bootstrap.isolation.requesters`.";
    ephemeralDrivers = output (types.attrsOf types.str) "Volumes that a drained worker may lose, for `idr.kubernetes-drain-controller.ephemeralDrivers`.";
  };
  config = {
    id = declarationId;
    worker = workerWith cfg;
    inherit workerModuleFor;
    workerModule = workerModuleFor (lib.attrNames templates);
    expected = checked {
      id = declarationId;
      templates = lib.attrNames templates;
      bindings = map (o: o.metadata.name) bindingObjects;
    };
    capabilities = checked (map names.capability (lib.attrNames templates));
    requesters.pod-mesh = cfg.controllerUser;
    ephemeralDrivers.${names.driver} = names.key;
    inventories = checked {
      pod-mesh-templates = {
        inherit (names) apiVersion;
        kind = "PodMeshTemplate";
        resources = declared templateObjects;
      };
      pod-mesh = {
        inherit (names) apiVersion;
        kind = "PodMeshBinding";
        resources = declared bindingObjects;
      };
    };
    infrastructure = [
      {resources = import ./crds.nix {inherit lib;};}
      {
        resources =
          grant "ClusterRole" {name = "idr-mesh-controller";} [
            (rule [names.group] kinds read)
            (rule [names.group] ["podmeshbindings"] ["patch"])
            (rule [names.group] ["podmeshbindings/status"] ["update"])
            ((rule [names.group] ["podmeshregistries"] ["get" "update"]) // {resourceNames = [names.registry];})
            # Also to tell that a withdrawn binding's namespace is gone.
            (rule [""] ["namespaces"] ["get"])
            # In every namespace: a withdrawn binding still has Pods to replace
            # in one that the declaration no longer names.
            (rule [""] ["pods"] read)
            ((rule [""] ["configmaps"] read) // {resourceNames = ["idr-deployment"];})
            (rule [names.group] ["podreplacements"] (read ++ ["create" "delete"]))
          ]
          controllerSubject
          ++ grant "ClusterRole" {name = "idr-mesh-workers";} ([(rule [names.group] kinds read)] ++ namespaceRules) {
            kind = "Group";
            name = "system:nodes";
          };
      }
      {
        resources = [
          {
            inherit (names) apiVersion;
            kind = "PodMeshRegistry";
            metadata.name = names.registry;
          }
        ];
      }
      {inherit (admission) resources;}
    ];
  };
}
