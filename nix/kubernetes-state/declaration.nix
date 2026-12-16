{
  idr-lib,
  pkgs,
}: {
  config,
  lib,
  ...
}: let
  cfg = config;
  inherit (lib) mkOption types;
  inherit (idr-lib) kubernetes isSecret;
  inherit (cfg) api;
  owner = cfg.name;
  # The drain controller also reads the offer of standalone Pods.
  maintained = lib.mapAttrs (_: s:
    s
    // {writers = lib.optional (cfg.bootstrapUser != null) cfg.bootstrapUser ++ s.writers;}
    // lib.optionalAttrs (cfg.maintenance != null) {
      controllers =
        s.controllers
        // {
          ${cfg.maintenance} =
            (s.controllers.${cfg.maintenance} or [])
            ++ [
              {
                apiGroups = ["coordination.k8s.io"];
                resources = ["leases"];
                verbs = ["get"];
                resourceNames = ["idr-publisher"];
              }
            ];
        };
    })
  cfg.namespaces;
  policies = lib.mapAttrs (namespace: scope:
    import ./admission.nix {
      inherit lib namespace owner scope;
      inherit (cfg) publisher limitedWriters;
    })
  maintained;
  opt = type: description: mkOption {inherit type description;};
  list = type: description:
    mkOption {
      type = types.listOf type;
      default = [];
      inherit description;
    };
  label = types.addCheck (types.strMatching "[a-z0-9]([-a-z0-9]*[a-z0-9])?") (s: builtins.stringLength s <= 63);
  value = types.nullOr (types.oneOf [types.str types.bool types.int types.float idr-lib.types.settingsSecret (types.listOf value) (types.attrsOf value)] // {description = "JSON value or secret";});
  apiGroup = types.addCheck (types.strMatching "[a-z0-9.-]*") (g: !(lib.elem g ["rbac.authorization.k8s.io" "admissionregistration.k8s.io" "certificates.k8s.io" "authorization.k8s.io" "authentication.k8s.io"]));
  resource = types.addCheck (types.strMatching "[a-z0-9-]+(/[a-z0-9-]+)?") (r: !(lib.elem r ["serviceaccounts/token" "pods/exec" "pods/attach" "pods/proxy" "pods/portforward"]));
  # Only trusted Nix settings add custom namespaced grants. Rendered
  # manifests cannot supply RBAC rules or arbitrary resource strings.
  rules = types.listOf (types.submodule {
    options = {
      apiGroups = opt (types.nonEmptyListOf apiGroup) "API groups of this namespaced rule.";
      resources = opt (types.nonEmptyListOf resource) "Namespaced REST resource names.";
      verbs = opt (types.nonEmptyListOf (types.enum ["get" "list" "watch" "patch" "update" "create" "delete"])) "Permitted operations.";
      resourceNames = list types.nonEmptyStr "Limit access to these object names.";
    };
  });
  user = types.addCheck types.nonEmptyStr (s: !(lib.elem s ["system:anonymous" "system:authenticated" "system:unauthenticated" "*"]));
  scopeOptions = {
    resources = list (types.attrsOf value) "Native Kubernetes objects in this scope. A secret in Secret.data supplies the unencoded bytes.";
    files = list types.path "Build outputs containing public JSON or YAML manifests in this scope.";
    retire = list (types.submodule {
      options = {
        apiVersion = opt types.nonEmptyStr "Served API version.";
        kind = opt types.nonEmptyStr "Resource kind.";
        name = opt types.nonEmptyStr "Name of the object to retire.";
        uid = opt types.nonEmptyStr "Expected live UID. A replacement is never retired.";
      };
    }) "Explicit retirements in this scope after successful application.";
  };
  scope = namespace: s: {
    inherit namespace;
    inherit (s) resources files retire;
    retryToken = s.retryToken or false;
    probe =
      if namespace == ""
      then null
      else policies.${namespace}.probe;
  };
  scopes = [(scope "" cfg.cluster)] ++ lib.mapAttrsToList scope cfg.namespaces;
  collect = x:
    if isSecret x
    then [x]
    else if lib.isList x
    then lib.concatMap collect x
    else if lib.isAttrs x && !(x ? outPath)
    then collect (lib.attrValues x)
    else [];
  payload = lib.unique (collect scopes);
  # Values that a rollback may need, although no resource contains them.
  previous = lib.subtractLists payload (lib.filter (s: (s.source.previousOf or null) != null) (lib.attrValues cfg.secrets));
  credentials =
    {
      cert = api.client.cert;
      certKey = api.client.certKey;
    }
    // lib.listToAttrs (lib.imap0 (i: value: lib.nameValuePair "payload${toString i}" value) payload)
    // lib.listToAttrs (lib.imap0 (i: value: lib.nameValuePair "previous${toString i}" value) previous);
  # Keep nulls in CRs. A marker in user input must never resolve a credential.
  encode = x:
    if isSecret x
    then {__idrCredential = lib.lists.findFirstIndex (s: s.path == x.path) null payload;}
    else if lib.isList x
    then map encode x
    else if lib.isAttrs x && !(x ? outPath)
    then
      if x ? __idrCredential
      then throw "Reserved __idrCredential in Kubernetes resource"
      else lib.mapAttrs (_: encode) x
    else x;
  source = assert lib.assertMsg (lib.all label.check (lib.attrNames cfg.namespaces)) "Kubernetes namespaces must be DNS labels.";
    pkgs.writeText "kubernetes-state.json" (builtins.toJSON {
      inherit owner;
      scopes = encode scopes;
    });
  prog = lib.getExe (pkgs.callPackage ./. {});
  plan =
    pkgs.runCommand "kubernetes-state-plan.json" {
      nativeBuildInputs = [(pkgs.callPackage ../kubernetes-bootstrap/manifests {})];
    } ''
      ${prog} validate ${source} "$out"
    '';
  endpoint = builtins.match "https://([a-zA-Z0-9.-]+|[[][0-9a-fA-F:]+[]])(:([0-9]+))?(/.*)?" api.server;
  command = assert lib.assertMsg (endpoint != null && (api.tlsServerName == null || builtins.match "[A-Za-z0-9.-]+" api.tlsServerName != null)) "Kubernetes state needs an HTTPS endpoint and valid TLS server name."; let
    files = pkgs.writeText "credentials.json" (builtins.toJSON (lib.mapAttrs (_: s: toString s.path) credentials));
    arguments = [
      "run"
      plan
      (lib.removeSuffix "/" api.server)
      (
        if api.tlsServerName == null
        then ""
        else api.tlsServerName
      )
      "${api.caFile}"
      files
      (
        if cfg.wait
        then "wait"
        else "apply"
      )
      (toString cfg.timeout)
    ];
  in
    pkgs.runCommand "apply-${owner}" {
      nativeBuildInputs = [pkgs.makeWrapper];
      meta.mainProgram = "apply-${owner}";
    } ''
      makeWrapper ${prog} "$out/bin/apply-${owner}" \
        --prefix PATH : ${lib.makeBinPath [pkgs.openssl]} \
        --add-flags ${lib.escapeShellArg (lib.escapeShellArgs arguments)}
    '';
  output = type: default: description:
    mkOption {
      inherit type default description;
      readOnly = true;
      defaultText = lib.literalMD "Derived from the cluster declaration.";
    };
in {
  options = {
    publisher = opt user "Kubernetes username for the limited publisher. Use a dedicated identity.";
    bootstrapUser = mkOption {
      type = types.nullOr user;
      default = null;
      description = "Admit the user that installs the bootstrap bundle as a writer in every declared namespace, including imported ones. This grants no RBAC rights.";
    };
    maintenance = mkOption {
      type = types.nullOr user;
      default = null;
      description = "API username of the worker drain controller. Admits it to every namespace below, to move and replace Pods there.";
    };
    limitedWriters = list (types.submodule {
      options = {
        users = list user "Trusted usernames.";
        groups = list user "Trusted groups.";
        apiGroup = opt apiGroup "API group of the resources.";
        resources = opt (types.nonEmptyListOf resource) "Namespaced REST resource names. A subresource such as `widgets/status` needs an entry of its own.";
        operations = opt (types.nonEmptyListOf (types.enum ["CREATE" "UPDATE" "DELETE"])) "Admitted operations. A patch is an `UPDATE`.";
      };
    }) "Writers, such as a network agent, admitted to every namespace below for the listed resources only. No RBAC grants are implied.";
    name = opt label "Stable cluster declaration name used for ownership.";
    api = opt (types.addCheck kubernetes.types.api (x: x ? client && x.client != null)) "HTTPS API endpoint, CA bundle, optional TLS server name and client leaf for the full command.";
    wait = mkOption {
      type = types.bool;
      default = false;
      description = "Also wait for readiness of standard Kubernetes workloads.";
    };
    timeout = mkOption {
      type = types.ints.positive;
      default = 180;
      description = "Seconds to allow retries for API availability, conflicts and readiness.";
    };
    secrets = mkOption {
      type = types.lazyAttrsOf idr-lib.types.secret;
      default = {};
      description = "Named runtime files for references inside resources. A rollback also finds the previous credentials in a secret with `previousOf` that no resource references.";
    };
    cluster = mkOption {
      type = types.submodule {options = scopeOptions;};
      default = {};
      description = "Opt-in cluster-scoped resources. Omission leaves them in place.";
    };
    namespaces = mkOption {
      type = types.attrsOf (types.submodule {
        options =
          scopeOptions
          // {
            writers = list user "Additional trusted usernames admitted to this namespace. No RBAC grants are implied.";
            groups = list user "Additional trusted groups admitted to this namespace. No RBAC grants are implied.";
            controllers = mkOption {
              type = types.attrsOf rules;
              default = {};
              description = "Explicit namespaced Role rules by trusted controller username. Each controller is also admitted.";
            };
            publisherRules = mkOption {
              type = rules;
              default = [];
              description = "Additional namespaced Role rules for the publisher, e.g. for custom resources.";
            };
            retryToken = mkOption {
              type = types.bool;
              default = false;
              description = "Announce every deployment in the ConfigMap `idr-deployment`, also an unchanged one. Controllers such as the Pod mesh's retry a paused rollout on it.";
            };
            podSecurity = mkOption {
              type = types.enum ["restricted" "baseline" "privileged"];
              default = "restricted";
              description = "Pod Security Admission level of the namespace. Bootstrap also changes it on an existing namespace. Relax only for trusted workloads.";
            };
          };
      });
      default = {};
      description = "Exclusively managed namespaces with scoped write admission and cleanup.";
    };
    bootstrap = output types.package (let
      settings = pkgs.writeText "bootstrap.json" (builtins.toJSON {
        inherit (cfg) publisher maintenance;
        namespaces =
          lib.mapAttrs (name: s: {
            inherit (s) publisherRules controllers podSecurity;
            admission = policies.${name}.resources;
          })
          maintained;
      });
    in
      pkgs.runCommand "bootstrap-${owner}" {} ''
        ${prog} bootstrap ${plan} ${settings} "$out"
      '') "Privileged namespace creation, admission and scoped RBAC manifests for kubectl.";
    manifests = output types.package (pkgs.runCommand "kubernetes-${owner}" {} ''
      ${prog} export ${plan} "$out"
    '') "Complete public manifests, available only for declarations without runtime values in objects.";
    command = output types.package command "Command that applies this cluster declaration once.";
    credentials = (output types.raw credentials "Runtime credentials for the service.") // {internal = true;};
  };
}
