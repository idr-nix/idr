# Bridges between the machine's own network namespace, where programs such as
# its nix-daemon run, and the mesh. A bridge is a mesh workload. Programs of
# the machine reach the hosts that it names, and the forward proxies of its
# gateways, at loopback addresses of its own; mesh peers reach ports of the
# machine through it. Each connection is passed on as it is, by
# systemd-socket-proxyd: a socket on one side, a proxy on the other. On the
# machine, nftables redirects a connection from the port that a program asks
# for to its socket's own port: a socket at the asked port could not share it
# with a program that listens at every address.
top: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.bridges;
  meshNames = import ../mesh/names.nix {inherit lib;};
  proxyd = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd";
  label = "[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?";
  hostPort = types.strMatching "${label}([.]${label})*:[1-9][0-9]{0,4}";
  split = entry: let
    parts = builtins.match "(.+):([0-9]+)" entry;
  in {
    host = lib.toLower (lib.head parts);
    port = lib.last parts;
  };

  # What a bridge serves: its hosts, each at an address of its own, and the
  # forward proxy grants of its gateways, at the first address.
  plan = name: bridge: let
    service = config.system.services.${name};
    entries = lib.unique (map split bridge.hosts);
    names = lib.sort lib.lessThan (lib.unique (map (entry: entry.host) entries));
    addressOf = host: "${bridge.network}.${toString (2 + lib.lists.findFirstIndex (other: other == host) 0 names)}";
    grants = lib.concatLists (lib.mapAttrsToList (gateway: entry:
      lib.optionals (entry.egress != null) (
        lib.optional (entry.egress.forwardProxy.url != null) {
          inherit gateway;
          grant = null;
          inherit (entry) id;
          proxy = entry.egress.forwardProxy;
        }
        ++ lib.mapAttrsToList (grant: proxy: {
          inherit gateway grant proxy;
          inherit (entry) id;
        })
        entry.egress.forwardProxies
      ))
    service.idr.envoy.gateways);
    hosts = lib.imap0 (index: entry:
      entry
      // {
        unit = "host${toString index}-${entry.port}";
        address = addressOf entry.host;
      })
    entries;
    proxies = lib.imap0 (index: grant:
      grant
      // {
        unit = "proxy${toString index}";
        address = "${bridge.network}.1";
        port = toString grant.proxy.port;
      })
    grants;
    # The sockets of an address's hosts and proxies take the bridge's port
    # and the ones after it.
    withSocket = front: let
      shared = lib.filter (other: other.address == front.address) (hosts ++ proxies);
      port = bridge.port + lib.lists.findFirstIndex (other: other.unit == front.unit) 0 shared;
    in
      front
      // {
        socketPort = port;
        socket = "${front.address}:${toString port}";
      };
  in {
    inherit names addressOf;
    hosts = map withSocket hosts;
    proxies = map withSocket proxies;
  };

  # A proxy's URL with its first password, under the user name that the
  # gateway takes it with.
  urlScript = address: port: ''
    let password = $env.PASSWORD | str trim --right --char "\n"
    let user = $"idr-($password | hash sha256 | str substring 0..15)"
    $"http://($user):($password | url encode --all)@${address}:${port}"
  '';
in {
  options.idr.bridges = mkOption {
    default = {};
    description = ''
      Bridges between the machine and the mesh, by the name of the mesh
      workload, `system.services.<name>`, that each runs as. Its gateways and
      peers are that workload's settings.
    '';
    type = types.attrsOf (types.submodule ({name, ...}: {
      options = {
        id = mkOption {
          type = types.strMatching "[0-9a-f]{12}";
          description = "Mesh ID of the bridge's workload.";
        };
        network = mkOption {
          type = types.strMatching "127[.]([0-9]{1,3})[.]([0-9]{1,3})";
          example = "127.0.2";
          description = ''
            The first three octets of the bridge's loopback addresses on the
            machine. Clients reach forward proxies at `<network>.1`.
            Each host has a separate address after it.
          '';
        };
        hosts = mkOption {
          type = types.listOf hostPort;
          default = [];
          example = ["cache.example.com:443"];
          description = ''
            Outbound TCP destinations as `host:port`. `/etc/hosts` maps each
            hostname to a bridge address. The bridge resolves the name in
            its mesh namespace. A name can select a peer by `<id>.mesh` or
            a match in the peer's `names`. It can also select an egress
            destination if `egress` registers it.
          '';
        };
        port = mkOption {
          type = types.port;
          default = 65000;
          description = ''
            First port of the bridge's sockets on the machine, to which
            nftables redirects the connections to its hosts and forward
            proxies. Those of one address take this port and the ones after
            it. A program of the machine that listens at every address can
            use the hosts' ports, but must leave these free.
          '';
        };
        egress = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          example = "outbound";
          description = ''
            Name under the workload's `idr.envoy.gateways` of the gateway
            whose `egress.hosts` get the bridge's hosts, except those that
            lead to a mesh peer.
          '';
        };
        ingress = mkOption {
          type = types.attrsOf hostPort;
          default = {};
          example = {"8080" = "127.0.0.1:8080";};
          description = ''
            TCP ports of the bridge's workload, each mapped to a
            `host:port` on the machine. Grant access to each port in the
            workload's `idr.mesh.peers`.
          '';
        };
        proxies = mkOption {
          type = types.attrsOf types.raw;
          readOnly = true;
          description = ''
            The forward proxies of the workload's gateways at the bridge's
            first address, as runtime secrets: by gateway, `forwardProxy` and
            `forwardProxies.<grant>`. Their `url` carries the grant's first
            password. Their `environment` is a systemd `EnvironmentFile`.
            It sets `http_proxy`, `https_proxy` and their uppercase forms
            to the URL. It lists the bridge's hostnames in `no_proxy` and
            `NO_PROXY`.
          '';
        };
      };
      config.proxies = let
        service = config.system.services.${name};
        made = (plan name cfg.${name}).proxies;
        of = proxy: {
          url = service.idr.secrets."${proxy.unit}-url";
          environment = service.idr.secrets."${proxy.unit}-environment";
        };
      in
        lib.mapAttrs (gateway: _:
          lib.optionalAttrs (lib.any (proxy: proxy.gateway == gateway && proxy.grant == null) made) {
            forwardProxy = of (lib.findFirst (proxy: proxy.gateway == gateway && proxy.grant == null) null made);
          }
          // {
            forwardProxies = lib.listToAttrs (map (proxy: lib.nameValuePair proxy.grant (of proxy)) (lib.filter (proxy: proxy.gateway == gateway && proxy.grant != null) made));
          })
        service.idr.envoy.gateways;
    }));
  };

  config = lib.mkIf (cfg != {}) (let
    all = lib.mapAttrsToList (name: bridge: {inherit name bridge;} // plan name bridge) cfg;
    fronts = lib.concatMap (entry: entry.hosts ++ entry.proxies) all;
  in {
    assertions = let
      claimed = lib.groupBy (claim: claim.host) (lib.concatMap (entry:
        map (host: {
          inherit host;
          inherit (entry) name;
        })
        entry.names)
      all);
    in
      [
        {
          assertion = lib.allUnique (lib.mapAttrsToList (_: bridge: bridge.network) cfg);
          message = "idr.bridges: each bridge needs a network of its own.";
        }
        {
          assertion = lib.all (bridge: bridge.network != "127.0.0") (lib.attrValues cfg);
          message = "idr.bridges: 127.0.0 holds the machine's own names, which its workloads see too; give the bridges other networks.";
        }
        {
          assertion = lib.all (claims: lib.length claims == 1) (lib.attrValues claimed);
          message = "idr.bridges: these hosts are claimed by more than one bridge: ${lib.concatStringsSep ", " (lib.attrNames (lib.filterAttrs (_: claims: lib.length claims > 1) claimed))}.";
        }
        {
          assertion = fronts == [] || config.networking.nftables.enable;
          message = "idr.bridges: nftables redirects connections to the bridges' sockets, so they need networking.nftables.enable.";
        }
      ]
      ++ lib.concatMap (entry: [
        {
          assertion = lib.length entry.names <= 253;
          message = "idr.bridges.${entry.name}: a network has addresses for 253 hosts.";
        }
        {
          assertion = lib.allUnique (map (proxy: proxy.proxy.port) entry.proxies);
          message = "idr.bridges.${entry.name}: the forward proxies of its gateways share a port, which they cannot at the bridge's first address.";
        }
        {
          assertion = lib.all (proxy: proxy.proxy.passwords != []) entry.proxies;
          message = "idr.bridges.${entry.name}: every program of the machine may connect to a bridge's forward proxies, which therefore need passwords.";
        }
        {
          assertion = lib.all (front: front.socketPort <= 65535) (entry.hosts ++ entry.proxies);
          message = "idr.bridges.${entry.name}: its sockets need ports above 65535; give it a lower port.";
        }
      ])
      all;

    networking.nftables.tables.idr_bridges = lib.mkIf (fronts != []) {
      family = "ip";
      content = ''
        chain output {
          type nat hook output priority dstnat; policy accept;
          ${lib.concatMapStringsSep "\n  " (front: "ip daddr ${front.address} tcp dport ${front.port} dnat to ${front.socket}") fronts}
        }
      '';
    };

    networking.hosts = lib.mkMerge (map (entry: lib.listToAttrs (map (host: lib.nameValuePair (entry.addressOf host) [host]) entry.names)) all);

    system.services =
      lib.mapAttrs (name: bridge: {config, ...}: let
        made = plan name bridge;
        gateway = config.idr.envoy.gateways.${bridge.egress};
        # Without the egress, whose names these hosts become.
        forwarded = lib.filter (entry: !(meshNames.inMesh (removeAttrs config.idr.mesh.peers [gateway.id]) entry.host)) made.hosts;
        # Passes the connections of a socket on to a target.
        forward = target: {
          serviceConfig = {
            ExecStart = "${proxyd} ${target}";
            DynamicUser = true;
          };
        };
        ingress = lib.mapAttrs' (port: target: lib.nameValuePair "ingress-${port}" {inherit port target;}) bridge.ingress;
      in {
        imports = [top.self.modules.service.envoy-gateways];
        idr.mesh.id = bridge.id;
        idr.mesh.units = map (entry: entry.unit) (made.hosts ++ made.proxies);
        idr.envoy.gateways = lib.mkIf (bridge.egress != null) {
          ${bridge.egress}.egress.hosts = map (entry: "${entry.host}:${entry.port}") forwarded;
        };
        # The workload itself only holds the namespace, in which the units of
        # its hosts and proxies run.
        process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
        systemd.service.serviceConfig.DynamicUser = true;

        # From the machine to the mesh: sockets at the bridge's addresses, and
        # proxies in the workload's namespace.
        systemd.sockets =
          lib.listToAttrs (map (front:
            lib.nameValuePair front.unit {
              wantedBy = ["sockets.target"];
              listenStreams = [front.socket];
            })
          (made.hosts ++ made.proxies))
          # From the mesh to the machine: sockets in the namespace, and
          # proxies on the machine.
          // lib.mapAttrs (unit: ingress: {
            # With the workload, after its namespace, which comes after the
            # boot's sockets.
            wantedBy = ["${name}.service"];
            unitConfig.DefaultDependencies = false;
            requires = ["idr-mesh-netns@${name}.service"];
            after = ["idr-mesh-netns@${name}.service"];
            conflicts = ["shutdown.target"];
            before = ["shutdown.target"];
            partOf = ["idr-mesh-netns@${name}.service"];
            listenStreams = ["[::]:${ingress.port}"];
            socketConfig.NetworkNamespacePath = "/run/idr-mesh-netns/${name}/namespace";
          })
          ingress;
        systemd.services =
          lib.listToAttrs (map (entry: lib.nameValuePair entry.unit (forward "${entry.host}:${entry.port}")) made.hosts)
          // lib.listToAttrs (map (proxy: lib.nameValuePair proxy.unit (forward "${proxy.id}.mesh:${toString proxy.proxy.port}")) made.proxies)
          // lib.mapAttrs (_: ingress: forward ingress.target) ingress;

        idr.secrets = lib.listToAttrs (lib.concatMap (proxy: let
          inherit (proxy) address port;
        in [
          (lib.nameValuePair "${proxy.unit}-url" {
            secrets.PASSWORD = lib.head proxy.proxy.passwords;
            exec = pkgs.writers.writeNu "bridge-proxy-url" (urlScript address port);
          })
          (lib.nameValuePair "${proxy.unit}-environment" {
            secrets.PASSWORD = lib.head proxy.proxy.passwords;
            exec = pkgs.writers.writeNu "bridge-proxy-environment" ''
              let url = do { ${urlScript address port} }
              let excluded = ${builtins.toJSON (lib.concatStringsSep "," made.names)}
              [http_proxy https_proxy HTTP_PROXY HTTPS_PROXY] | each {|variable| $"($variable)=($url)" }
              | append [$"no_proxy=($excluded)" $"NO_PROXY=($excluded)"]
              | str join "\n"
            '';
          })
        ]) (lib.filter (proxy: proxy.proxy.passwords != []) made.proxies));
      })
      cfg;
  });
}
