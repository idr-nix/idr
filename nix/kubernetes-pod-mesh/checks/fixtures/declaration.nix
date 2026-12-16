# The declarations that the check deploys one after the other.
{
  lib,
  # `idr.lib.kubernetesPodMesh` and the mesh service module.
  kubernetesPodMesh,
  mesh,
  pkgs,
}: let
  base = {
    ipv6Prefix = "fdb4:cb46:0ef1";
    installer = "bootstrap";
    controllerUser = "blue:pod-mesh";
    maintenance = ["blue:drain"];
    templates.voice = {
      declaration = {
        imports = [mesh];
        idr.mesh = {
          id = "111111111111";
          peers."222222222222" = {
            psk.path = "/run/psk";
            trust = ["ca"];
            inbound.http = {
              proto = "tcp";
              port = 8080;
            };
          };
        };
      };
      trust.enable = true;
      credentials = {
        account = {
          source.path = "/run/account";
          generation = "account-1";
          onChange = "reload";
          reload = {
            check = ["/check"];
            timeoutSeconds = 5;
          };
        };
        # Only the workers can tell its generation.
        token = {
          secret = {
            name = "token";
            key = "value";
          };
          onChange = "reload";
          reload.coordinated = false;
        };
        key = {
          source.path = "/run/key";
          generation = "key-1";
          onChange = "replace";
        };
      };
    };
    templates.open = {
      declaration = {
        imports = [mesh];
        idr.mesh.id = "444444444444";
      };
      imperative.namespaces = ["lab"];
    };
    bindings.voice = {
      template = "voice";
      namespace = "calls";
      serviceAccount = "voice";
      containers = ["voice"];
      trustContainers = ["voice"];
      credentials = {
        account = {
          containers = ["voice"];
          mountPath = "/run/account";
        };
        token.containers = ["voice"];
        key = {
          containers = ["voice"];
          mountPath = "/run/key";
        };
      };
      writers.users = ["publisher"];
    };
  };
  deploy = changes: let
    module = {...}: {imports = [base] ++ changes;};
    d = kubernetesPodMesh pkgs module;
  in {
    inherit module;
    inherit (d) id infrastructure;
    inventories = map (name: d.inventories.${name}.resources) ["pod-mesh-templates" "pod-mesh"];
    # What a worker needs for a Node label, as its maintenance certifies it.
    generations = lib.mapAttrs (_: t: t.generation) d.worker.templates;
    controller = d.expected;
  };
  account = n: {templates.voice.credentials.account.generation = lib.mkForce "account-${toString n}";};
  key.templates.voice.credentials.key.generation = lib.mkForce "key-2";
  slower.templates.voice.drainSeconds = 5;
  raw.bindings.voice.rawNetworkContainers = ["voice"];
  # Another generation with the same approval revision, so that its Pods are
  # replaced only because of the version that workers implement.
  relaxed.templates.voice = {
    required = false;
    readinessGate = true;
    onAddressChange = "replace";
  };
in {
  # What the workers implement before they get the final template.
  earlier = deploy [relaxed];
  base = deploy [];
  account2 = deploy [(account 2)];
  account3 = deploy [(account 3)];
  key2 = deploy [(account 3) key];
  slower = deploy [(account 3) key slower raw];
  account4 = deploy [(account 4) key slower raw];
  relaxed = deploy [(account 4) key slower raw relaxed];
  # The service moves to another namespace.
  moved = deploy [(account 4) key slower raw relaxed {bindings.voice.namespace = lib.mkForce "lab";}];
}
