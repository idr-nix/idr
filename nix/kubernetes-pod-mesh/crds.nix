{lib}: let
  names = import ./names.nix;
  string = {type = "string";};
  boolean = {type = "boolean";};
  integer = {
    type = "integer";
    format = "int64";
    minimum = 0;
  };
  time = string // {format = "date-time";};
  digest = string // {pattern = "^[0-9a-f]{32}$";};
  text = maxLength: string // {inherit maxLength;};
  some = maxLength: text maxLength // {minLength = 1;};
  enum = values: string // {enum = values;};
  label = text 63 // {pattern = "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$";};
  short = text 40 // {pattern = "^[a-z0-9]([-a-z0-9]{0,38}[a-z0-9])?$";};
  map' = maxProperties: additionalProperties: {
    type = "object";
    inherit additionalProperties maxProperties;
  };
  set = maxItems: items: {
    type = "array";
    "x-kubernetes-list-type" = "set";
    inherit items maxItems;
  };
  object = required: properties:
    {
      type = "object";
      inherit properties;
    }
    // lib.optionalAttrs (required != []) {inherit required;};
  rule = rule: message: {inherit rule message;};
  conditions = {
    type = "array";
    maxItems = 8;
    "x-kubernetes-list-type" = "map";
    "x-kubernetes-list-map-keys" = ["type"];
    items = object ["type" "status" "reason"] {
      type = some 63;
      status = enum ["True" "False" "Unknown"];
      reason = some 63;
      message = text 4096;
      observedGeneration = integer;
      lastTransitionTime = time;
    };
  };
  definition = kind: plural: extra: schema: {
    apiVersion = "apiextensions.k8s.io/v1";
    kind = "CustomResourceDefinition";
    metadata.name = "${plural}.${names.group}";
    spec = {
      inherit (names) group;
      scope = "Cluster";
      names = {
        inherit kind plural;
        singular = lib.toLower kind;
        listKind = "${kind}List";
      };
      versions = [
        ({
            name = "v1";
            served = true;
            storage = true;
            schema.openAPIV3Schema = schema;
          }
          // extra)
      ];
    };
  };
  envelope' = fields: object [] (envelope // fields);
  envelope = {
    apiVersion = string;
    kind = string;
    metadata = {
      type = "object";
      properties.name = text 253;
    };
  };
in [
  (definition "PodMeshTemplate" "podmeshtemplates" {} (object ["spec"] (envelope
    // {
      spec = object ["admission" "generation" "serviceID" "shared" "required" "readinessGate" "trust" "dns" "resolver" "drainSeconds" "onBindingChange" "onAddressChange"] {
        admission = digest;
        generation = digest;
        serviceID = string // {pattern = "^[0-9a-f]{12}$";};
        shared = boolean;
        required = boolean;
        readinessGate = boolean;
        trust = boolean;
        resolver = text 320;
        dns = enum ["Mesh" "None"];
        drainSeconds = integer // {maximum = 3600;};
        onBindingChange = enum ["Replace" "None"];
        onAddressChange = enum ["Replace" "None"];
        credentials = map' 33 (object ["delivery" "generation" "onChange" "coordinated" "timeoutSeconds"] {
          delivery = enum ["Projection" "Secret" "Trust"];
          generation = text 128;
          onChange = enum ["None" "Reload" "Replace"];
          coordinated = boolean;
          timeoutSeconds = integer;
        });
        imperative = object [] {
          namespaces = set 1024 label;
          credentials = set 32 short;
        };
      };
    })))
  (definition "PodMeshBinding" "podmeshbindings" {
      subresources.status = {};
      additionalPrinterColumns = [
        {
          name = "Template";
          type = "string";
          jsonPath = ".spec.template";
        }
        {
          name = "Approved";
          type = "string";
          jsonPath = ''.status.conditions[?(@.type=="Approved")].status'';
        }
        {
          name = "Settled";
          type = "string";
          jsonPath = ''.status.conditions[?(@.type=="Settled")].status'';
        }
        {
          name = "Reason";
          type = "string";
          jsonPath = ''.status.conditions[?(@.type=="Settled")].reason'';
        }
      ];
    } (object ["spec"] (envelope
        // {
          spec =
            object ["namespace" "namespaceUID" "serviceAccountName" "template"] {
              namespace = label;
              namespaceUID = some 64;
              serviceAccountName = some 188;
              template = short;
              containers = (set 64 label) // {default = [];};
              trustContainers = (set 64 label) // {default = [];};
              rawNetworkContainers = (set 64 label) // {default = [];};
              credentials =
                map' 32 (object ["containers"] {
                  containers = (set 64 label) // {minItems = 1;};
                  mountPath = string // {pattern = "^/[^:]{1,255}$";};
                })
                // {default = {};};
              writers = object [] {
                users = (set 64 (some 256)) // {default = [];};
                groups = (set 64 (some 256)) // {default = [];};
              };
              controllers = (set 64 (some 256)) // {default = [];};
              wait = enum ["Auto" "Always" "Never"] // {default = "Auto";};
            }
            // {
              "x-kubernetes-validations" = [
                (rule "self.__namespace__ == oldSelf.__namespace__ && self.namespaceUID == oldSelf.namespaceUID && self.serviceAccountName == oldSelf.serviceAccountName" "A binding keeps its namespace, namespace UID and ServiceAccount. Delete it and create another")
              ];
            };
          status = object [] {
            observedGeneration = integer;
            declaration = text 64;
            approval = object ["generation" "revision" "template" "templateGeneration" "readinessGate" "dns" "drainSeconds" "credentials" "containers" "trustContainers" "rawNetworkContainers" "grants"] {
              template = short;
              containers = set 64 label;
              trustContainers = set 64 label;
              rawNetworkContainers = set 64 label;
              grants = map' 32 (object ["containers"] {
                containers = set 64 label;
                mountPath = text 256;
              });
              generation = integer;
              revision = digest;
              templateGeneration = digest;
              readinessGate = boolean;
              dns = enum ["Mesh" "None"];
              drainSeconds = integer;
              credentials = map' 33 (enum ["Projection" "Secret" "Trust"]);
            };
            change = object ["id" "synchronous" "since"] {
              id = text 128;
              synchronous = boolean;
              since = time;
            };
            rotations = map' 33 (object ["generation" "phase" "attempt"] {
              generation = text 128;
              phase = enum ["Independent" "Rolling" "Paused" "Settled"];
              attempt = text 64;
              superseded = {
                type = "array";
                maxItems = 8;
                items = text 128;
              };
              turn = object ["podUID" "podName" "deadline"] {
                podUID = text 64;
                podName = text 253;
                deadline = time;
              };
              failure = object ["podUID" "podName" "message" "revisions" "retry"] {
                podUID = text 64;
                podName = text 253;
                message = text 1024;
                revisions = {
                  type = "array";
                  maxItems = 256;
                  items = text 320;
                };
                retry = text 512;
              };
            });
            pods = object [] {
              attached = integer;
              ready = integer;
              stale = integer;
              blocked = integer;
            };
            inherit conditions;
          };
        })
      // {
        "x-kubernetes-validations" = [
          (rule "self.metadata.name == self.spec.__namespace__ + '.' + self.spec.serviceAccountName" "Name the binding <namespace>.<ServiceAccount>")
        ];
      }))
  # The approved bindings by name, as "<UID>/<revision>", so that admission can
  # tell a mark without a binding.
  (definition "PodMeshRegistry" "podmeshregistries" {} (envelope' {
    bindings = map' 10000 (text 128);
  }))
  {
    apiVersion = "storage.k8s.io/v1";
    kind = "CSIDriver";
    metadata.name = names.driver;
    spec = {
      attachRequired = false;
      podInfoOnMount = true;
      fsGroupPolicy = "None";
      requiresRepublish = false;
      volumeLifecycleModes = ["Ephemeral"];
    };
  }
]
