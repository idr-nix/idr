top: {
  config,
  pkgs,
  lib,
  ...
}: let
  storage = import ./storage.nix {inherit top lib config;};
  inherit (lib) mkOption types;
  serviceModule = {
    _class = "service";
    options.idr.mountProviders = storage.providerOption true;
    options.services = services;
  };
  services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [serviceModule];
    });
  };
  consumers = config.idr.systemd.mountConsumers;
  required =
    lib.mapAttrs (_: paths: let
      uniquePaths = lib.unique paths;
      deps = map (path: storage.resolve path null) uniquePaths;
    in {
      paths = uniquePaths;
      units = lib.unique (lib.concatMap (d: d.units) deps);
      mounts = lib.unique (lib.concatMap (d: d.mounts) deps);
    })
    config.idr.systemd.requiredPaths;
  pathServices =
    lib.mapAttrs (_: deps: {
      requires = deps.units;
      unitConfig = {
        RequiresMountsFor = map storage.unitPath deps.paths;
        AssertPathIsMountPoint = lib.mkIf (deps.mounts != []) (map storage.escape deps.mounts);
      };
    })
    required;
  parents = lib.mapAttrs (_: entries: lib.unique (lib.concatMap (p: p.units) entries)) storage.parents;
  # A drop-in also works for an instance of a template. Defining a new
  # service for the instance would shadow the template's ExecStart.
  providerUnits = pkgs.linkFarm "idr-mount-providers" (lib.mapAttrs' (unit: entries: let
    paths = lib.unique (map (p: p.path) entries);
    mounts = lib.unique (lib.concatMap (p: p.mounts) entries);
    deps = lib.concatStringsSep " " parents.${unit};
  in
    lib.nameValuePair "lib/systemd/system/${unit}.d/idr-storage.conf" (pkgs.writeText "idr-storage.conf" ''
      [Unit]
      ${lib.concatMapStringsSep "\n" (path: "RequiresMountsFor=${storage.unitPath path}") paths}
      ${lib.concatMapStringsSep "\n" (path: "AssertPathIsMountPoint=${storage.escape path}") mounts}
      ${lib.optionalString (deps != "") ''
        Requires=${deps}
        After=${deps}
        PartOf=${deps}
      ''}
    ''))
  storage.parents);
  graph = lib.zipAttrsWith (_: lib.concatLists) [
    consumers
    (lib.mapAttrs' (unit: deps: lib.nameValuePair (lib.removeSuffix ".service" unit) deps) parents)
  ];
  acyclic = seen: name:
    !(lib.elem name seen)
    && lib.all (unit: acyclic ([name] ++ seen) (lib.removeSuffix ".service" unit)) (graph.${name} or []);
  systemctl = "${config.systemd.package}/bin/systemctl";
  # A dependency failure cancels the start job before the service can
  # retry it. Retain demand separately, including across a provider's
  # own retries. PartOf cancels demand on an explicit consumer stop.
  recover = pkgs.writers.writeNu "idr-storage-resume" ''
    def main [pending: string, consumer: string, ...providers: string] {
      if (^${systemctl} is-active --quiet $pending | complete).exit_code != 0 { return }
      # A failed parent can cancel its child's job before the child ran.
      # The final consumer owns all demand, including for those children.
      for p in $providers {
        let status = (^${systemctl} show $p -p ActiveState --value | str trim)
        if $status == "inactive" {
          if (^${systemctl} --job-mode=fail start $p | complete).exit_code != 0 { return }
        } else if $status != "active" { return }
      }
      if (^${systemctl} is-active --quiet $pending | complete).exit_code != 0 { return }
      ^${systemctl} --no-block --job-mode=fail start $consumer
      ^${systemctl} --no-block stop $pending
    }
  '';
  # StopWhenUnneeded only applies once a service is active. A failed
  # attachment can stay in auto-restart after the last waiter goes away.
  cancel = pkgs.writers.writeNu "idr-storage-cancel" ''
    def main [request: string, ...providers: string] {
      for provider in $providers {
        let state = (^${systemctl} show $provider -p StopWhenUnneeded -p ActiveState -p RequiredBy -p BoundBy -p WantedBy -p UpheldBy
          | lines | parse "{key}={value}" | transpose --header-row --as-record)
        if $state.StopWhenUnneeded != "yes" or $state.ActiveState != "activating" { continue }
        let clients = ([$state.RequiredBy $state.BoundBy $state.WantedBy $state.UpheldBy]
          | str join " " | split row ' ' | where {|name| $name != "" and $name != $request })
        mut needed = false
        for client in $clients {
          let status = (^${systemctl} show $client -p ActiveState -p Job
            | lines | parse "{key}={value}" | transpose --header-row --as-record)
          if $status.ActiveState == "deactivating" { continue }
          if $status.Job != "" or $status.ActiveState not-in [inactive failed] { $needed = true; break }
        }
        # A quick retry may already have a start job queued behind us.
        if not $needed { ^${systemctl} --no-block stop $provider }
      }
    }
  '';
  dependencies = name: declared: let
    providers = lib.unique declared;
    unit = "${name}.service";
    request = "idr-storage-request@${name}";
    pending = "${request}.service";
    args = lib.concatStringsSep " " providers;
    active = providers != [] && storage.enabled unit;
    # A retry can finish before an earlier recovery job exits. Give each
    # provider a separate trigger and let systemd cancel it on dependency
    # failure, before the recovery program starts.
    trigger = provider: "idr-storage-resume@${name}-${builtins.substring 0 12 (builtins.hashString "sha256" provider)}";
    resumes = map (provider: "${trigger provider}.service") providers;
  in {
    units = lib.listToAttrs (map (provider:
      lib.nameValuePair "${trigger provider}.service" {
        enable = active;
        wantedBy = [provider];
        text = ''
          [Unit]
          Description=Resume ${name} after ${provider} returns
          Requisite=${provider}
          Before=${unit}
          After=${pending} ${args}

          [Service]
          Type=oneshot
          ExecStart=${recover} ${pending} ${unit} ${args}
        '';
      })
    providers);
    services = {
      ${name} = {
        wants = lib.optional active pending;
        after = lib.optionals active ([pending] ++ providers);
        partOf = lib.optionals active providers;
      };
      ${request} = {
        enable = active;
        description = "Pending storage request of ${name}";
        before = providers;
        wants = providers ++ resumes;
        partOf = [unit];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          SuccessExitStatus = "SIGTERM";
          ExecStart = "${pkgs.coreutils}/bin/true";
          ExecStopPost = "${cancel} ${pending} ${args}";
        };
      };
    };
  };
  requests = lib.mapAttrsToList dependencies consumers;
in {
  options = {
    system.services = services;
    idr.mountProviders = storage.providerOption false;
    idr.systemd.requiredPaths = mkOption {
      type = types.attrsOf (types.listOf storage.path);
      default = {};
      description = ''
        Absolute host paths whose storage must be available before a service
        starts, keyed by systemd service name without the .service suffix.
        Pull in filesystem mounts and registered mount providers for each
        path. The file itself need not exist.
      '';
    };
    idr.systemd.mountConsumers = mkOption {
      internal = true;
      type = types.lazyAttrsOf (types.listOf types.str);
      default = {};
      description = "Provider service dependencies by consuming unit.";
    };
  };
  config = {
    systemd.packages = lib.optional (parents != {}) providerUnits;
    idr.systemd.mountConsumers = lib.mapAttrs (_: deps: deps.units) (lib.filterAttrs (_: deps: deps.units != []) required);
    systemd.services = lib.mkMerge ([pathServices] ++ map (r: r.services) requests);
    systemd.units = lib.mkMerge (map (r: r.units) requests);
    assertions =
      storage.assertions
      ++ lib.mapAttrsToList (name: _: {
        assertion = !storage.enabled "${name}.service" || acyclic [] name;
        message = "Storage provider dependency cycle involving ${name}.";
      })
      graph
      ++ lib.concatLists (lib.mapAttrsToList (name: providers:
        map (p: {
          assertion = !storage.enabled "${name}.service" || storage.enabled p;
          message = "Mount provider ${p} for ${name} is disabled or missing.";
        })
        providers)
      graph);
  };
}
