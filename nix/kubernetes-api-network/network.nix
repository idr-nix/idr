{
  idr-lib,
  lib,
}: pkgs: {
  advertisements,
  ingress,
  ingressConnections ? 1024,
  egress,
  apiID ? ingress.id,
  apiPort ? ingress.port,
  kubelets,
  serviceCIDR,
  podCIDRs,
  ports,
  webhookURLs ? {},
  metricsPort ? 9902,
}: let
  inherit (idr-lib) isIPv4 isIPv6 envoySourceRange hardening;
  inherit (idr-lib.ip) contains isNetwork;
  envoy = import ./envoy.nix {inherit pkgs lib metricsPort hardening;};
  validId = id: builtins.match "[0-9a-f]{12}" id != null;
  private = ip: isIPv4 ip && builtins.match "(10|172[.](1[6-9]|2[0-9]|3[01])|192[.]168)[.].*" ip != null;
  cidr = range: let
    parts = lib.splitString "/" range;
    ip = lib.head parts;
    bits = lib.toIntBase10 (lib.last parts);
    v4 = private ip;
    minimum =
      if lib.hasPrefix "10." ip
      then 8
      else if lib.hasPrefix "172." ip
      then 12
      else 16;
  in
    assert lib.assertMsg (lib.length parts
      == 2
      && (
        if v4
        then bits >= minimum && bits <= 32
        else isIPv6 ip && builtins.match "[fF][cCdD][0-9a-fA-F]{2}:.*" ip != null && bits >= 7 && bits <= 128
      )) "Use private cluster ranges, got ${range}."; {
      address_prefix = ip;
      prefix_len = bits;
    };
  service = cidr serviceCIDR;
  overlaps = a: b: contains a b || contains b a;
  tcp = port: {
    proto = "tcp";
    inherit port;
  };
  pools = lib.attrNames kubelets;
  fromPods = ''iifname { "lxc*", "cilium_host" }'';
  # Match only canonical decimal IPs. Never send a DNS name to a worker.
  octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  authority = "(${octet}[.]){3}${octet}:(${lib.concatMapStringsSep "|" toString ports})";
  transport = config: {
    idr.slice = {
      enable = true;
      inherit (config.idr.slice) name;
    };
    idr.network =
      if config.idr.kubernetes-node.transport.physical != null
      then {placement = "physical";}
      else {join = config.systemd.unitName;};
  };
  socket = "@idr-kubernetes-${apiID}";
  webhookSocket = "${socket}-urls";
  selection = name: path: {
    inherit name;
    connection = {
      proxyProtocol = "HTTPConnect";
      transport.uds.udsName = path;
    };
  };
  # Kubernetes sends URL webhooks through controlplane. The cluster
  # selector remains limited to Service addresses and kubelets.
  selector = pkgs.writeText "kubernetes-egress.json" (builtins.toJSON {
    apiVersion = "apiserver.k8s.io/v1beta1";
    kind = "EgressSelectorConfiguration";
    egressSelections =
      [(selection "cluster" socket)]
      ++ lib.optional (webhookURLs != {}) (selection "controlplane" webhookSocket);
  });
  validURL = hostPort: let
    label = "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
    match = builtins.match "(${label}([.]${label})*):([1-9][0-9]{0,4})" hostPort;
    target = webhookURLs.${hostPort};
  in
    match
    != null
    && builtins.stringLength (lib.head match) <= 253
    && lib.types.port.check (lib.toInt (lib.last match))
    && validId target.id
    && lib.types.port.check target.port;
in
  assert lib.assertMsg (lib.all validURL (lib.attrNames webhookURLs)) "Declare each webhookURL as hostname:port mapped to a mesh ID and port.";
  assert lib.assertMsg (lib.all validId (pools ++ [apiID ingress.id egress.id]) && lib.all lib.types.port.check (ports ++ lib.attrValues kubelets ++ [apiPort ingress.port egress.port metricsPort])) "Invalid API network mesh ID or TCP port.";
  assert lib.assertMsg (lib.types.ints.positive.check ingressConnections) "Give the worker's Pods a positive ingressConnections limit.";
  assert lib.assertMsg (isIPv4 service.address_prefix && ports != [] && pools != [] && podCIDRs != [] && lib.all (r: builtins.deepSeq (cidr r) true) podCIDRs) "Declare an IPv4 primary Service CIDR, callback ports, worker pools and Pod ranges.";
  assert lib.assertMsg (isIPv4 (cidr advertisements).address_prefix && isNetwork advertisements && !lib.any (overlaps advertisements) ([serviceCIDR] ++ podCIDRs)) "Give the API advertisements a private IPv4 range apart from the Service and Pod ranges."; {
    api = {config, ...}: {
      idr.mesh.peers.${egress.id}.psk = egress.psk;
      idr.kube-apiserver.flags = {
        egress-selector-config-file = selector;
        enable-aggregator-routing = false;
        kubelet-preferred-address-types = "Hostname";
      };
      assertions = [
        {
          assertion =
            config.idr.mesh.id
            == apiID
            && config.idr.kube-apiserver.port == apiPort
            && isIPv4 config.idr.kube-apiserver.advertiseAddress
            && contains advertisements config.idr.kube-apiserver.advertiseAddress
            && lib.head (lib.splitString "," config.idr.kube-apiserver.serviceClusterIPRange) == serviceCIDR
            && lib.all (id: config.idr.mesh.peers ? ${id}) (pools ++ map (target: target.id) (lib.attrValues webhookURLs));
          message = "Match the API mesh ID, secure port, advertisements, primary Service CIDR and worker and webhook peers to kubernetesApiNetwork.";
        }
      ];
      services.selector = {
        imports = [
          (envoy.connect {
            address.pipe.path = socket;
            inherit webhookURLs webhookSocket;
            ranges = map (id:
              envoySourceRange {
                inherit id;
                inherit (config.idr.mesh) ipv6Prefix;
              })
            pools;
            routes =
              lib.mapAttrsToList (id: port:
                envoy.tunnel "direct" "[a-z0-9]([a-z0-9-]*[a-z0-9])?[.]${id}[.]mesh:${toString port}")
              kubelets
              ++ [(envoy.tunnel "peer" authority)];
            gateway = egress;
          })
          envoy.monitor.egress
        ];
        idr.network.join = config.systemd.unitName;
      };
    };

    physicalInputRules = ''
      ${fromPods} tcp dport ${toString apiPort} ct status dnat ct original ip daddr ${advertisements} accept
    '';

    worker = {config, ...}: let
      physical = config.idr.kubernetes-node.transport.physical != null;
      bootstrap = builtins.match "https://([^:/]+)(:([0-9]+))?(/.*)?" config.idr.kubernetes-node.api.server;
      bootstrapPort = builtins.elemAt bootstrap 2;
      host = "${ingress.id}.mesh";
      shared =
        bootstrap
        != null
        && lib.head bootstrap == host
        && (
          if bootstrapPort == null
          then 443
          else lib.toInt bootstrapPort
        )
        == ingress.port;
      local = config.services.ingress.idr.network.localAddresses.ipv4;
      port = toString apiPort;
      pool = config.idr.mesh.id;
    in {
      assertions = [
        {
          assertion = config.idr.mesh.peers ? ${ingress.id} && (kubelets.${pool} or null) == (config.services.kubelet.idr.kubelet.settings.port or 10250);
          message = "Declare this worker's ingress peer, pool and kubelet port in the API network.";
        }
        {
          assertion = !contains advertisements local;
          message = "The API advertisements ${advertisements} hold this worker's own address ${local}. Choose a range outside idr.network.addressing.ipv4Prefix.";
        }
      ];
      idr.network.links.physical.proxies = lib.mkIf physical (let
        maxConnections = lib.mkDefault (ingressConnections + 1024);
      in {
        # Kubelet and the Cilium agent share this proxy with the ingress.
        # Leave them connections when Pods use all of the ingress.
        api = lib.mkIf shared {inherit maxConnections;};
        pod-api = lib.mkIf (!shared) {
          listenOnPeer = true;
          inherit host maxConnections;
          inherit (ingress) port;
        };
      });
      services.ingress = {
        imports = [(transport config) (envoy.ingress ingressConnections (envoy.socket local apiPort) ingress) envoy.monitor.ingress];
        # The kernel looks up a route before the output chain below redirects
        # a connection of the worker or of a Pod on the host network. The mesh
        # or a private network has none for these addresses. Cilium must not
        # find this one for other Pods, whose connections it would send to lo.
        systemd.service.serviceConfig = let
          ip = arguments: "+${pkgs.iproute2}/bin/ip ${arguments}";
          clear = ip "rule flush table 6443";
        in {
          # The flush fails while the table has no route yet.
          ExecStartPre = ["-${ip "route flush table 6443"}" (ip "route replace ${advertisements} dev lo table 6443") clear (ip "rule add iif lo lookup 6443 priority 6443")];
          ExecStopPost = clear;
        };
        idr.network.ipv4.enable = true;
        # KPR translates the Service before this hook. Keep the API
        # advertisements local without adding them to any Node interface.
        idr.network.nftables.tables.kubernetes_api = {
          family = "ip";
          content = ''
            chain prerouting {
              type nat hook prerouting priority dstnat; policy accept;
              ${fromPods} ip daddr ${advertisements} tcp dport ${port} dnat to ${local}
            }
            chain output {
              type nat hook output priority dstnat; policy accept;
              ip daddr ${advertisements} tcp dport ${port} dnat to ${local}
            }
            chain input {
              type filter hook input priority filter; policy accept;
              iifname != "lo" ip daddr ${local} tcp dport ${port} ct original ip daddr != ${advertisements} drop
            }
          '';
        };
      };
    };

    gateway = {
      config,
      systemdPackage,
      ...
    }: let
      target = config.services.connect.idr.network.namespace;
      port = toString egress.port;
      directory = "idr-callback-${builtins.substring 0 16 (builtins.hashString "sha256" config.systemd.unitName)}";
      path = "/run/${directory}/connect.sock";
      admin = "/run/${directory}/admin.sock";
      inherit (config.services.cilium.idr.cilium) cni;
      gate = "${directory}-open";
      ready = "/run/${gate}/${cni.identity}.ready";
      pipe = path: {
        pipe = {
          inherit path;
          mode = 432; # 0660
        };
      };
      open = pkgs.writers.writeNu "open-callback-gateway" ''
        def --wrapped main [...check: string] {
          while (^$check.0 ...($check | skip 1) | complete).exit_code != 0 { sleep 2sec }
          touch ${ready}
          ^${systemdPackage}/bin/systemctl start --no-block ${config.services.connect.systemd.unitName}.service
        }
      '';
    in {
      services.callbacks = {
        imports = [envoy.monitor.callbacks];
        # Keep the proxy's supplementary group allocated across Envoy restarts.
        systemd.service.serviceConfig.Group = directory;
        idr.mesh = {
          id = egress.id;
          peers.${apiID} = {
            inherit (egress) psk;
            inbound.callbacks = tcp egress.port;
          };
          healthChecks.proxy.http = {
            inherit (egress) port;
            status = 403;
          };
        };
        idr.network.links.${target}.proxies = {
          callbacks = {
            listen = "[::]:${port}";
            target = path;
            targetGroup = directory;
          };
          # The gateway's Envoy may reach nothing on loopback.
          metrics = {
            enable = config.idr.telemetry.collecting;
            listen = "127.0.0.1:${toString metricsPort}";
            target = admin;
            targetGroup = directory;
          };
        };
      };
      services.connect = {
        imports = [
          (transport config)
          (envoy.connect {
            address = pipe path;
            admin = pipe admin;
            ranges = [service];
            routes = [(envoy.tunnel "direct" authority)];
          })
        ];
        # Until the agent first becomes ready, nothing translates Services,
        # yet the mesh would count a listening gateway as healthy. The
        # datapath keeps translating while the agent restarts, so the gateway
        # waits only after a boot, which empties /run, and for a datapath with
        # another identity, which replaces the old one. Neither unit waits in
        # a start job, which would hold up the boot.
        systemd.services.open = {
          description = "Open the callback gateway of ${config.systemd.unitName} once its Cilium agent is ready";
          wantedBy = ["multi-user.target"];
          serviceConfig = hardening.service {
            Type = "exec";
            RemainAfterExit = true;
            DynamicUser = false;
            PrivateNetwork = true;
            RestrictAddressFamilies = ["AF_UNIX"];
            RuntimeDirectory = gate;
            RuntimeDirectoryMode = "0700";
            Slice = "${config.idr.slice.name}.slice";
            ExecStart = "${open} ${lib.escapeShellArgs cni.healthCheck}";
          };
        };
        systemd.service = {
          unitConfig.ConditionPathExists = ready;
          # Socket load balancing precedes packet filtering. The Pod CIDR
          # includes Cilium's own router, so also refuse local delivery.
          serviceConfig = {
            Group = directory;
            RuntimeDirectory = directory;
            RuntimeDirectoryMode = "0750";
            IPAddressDeny = "any";
            IPAddressAllow = podCIDRs;
            RestrictNetworkInterfaces = "~lo";
          };
        };
      };
    };
  }
