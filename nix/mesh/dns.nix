{
  setupExe,
  reloadStep,
  meshServices,
}: {
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  cfg = config.idr.mesh;
  readerGroup = "idr-mesh-dns-readers";
  units = name: meshServices.${name}.networkUnits;
  resolverAction = name: unit: meshServices.${name}.joined.${unit}.onResolversChange or meshServices.${name}.onResolversChange;
  userNss = pkgs.linkFarm "idr-mesh-user-nss" [
    {
      name = "libnss_systemd.so.2";
      path = "${config.systemd.package}/lib/libnss_systemd.so.2";
    }
  ];
  services =
    lib.mapAttrs (name: service: let
      hash = builtins.hashString "sha256" name;
      subnet = lib.concatStringsSep ":" (lib.genList (index: builtins.substring (index * 4) 4 hash) 4);
    in {
      inherit hash;
      interface = "d${builtins.substring 0 14 hash}";
      clientAddress = "${cfg.dns.ipv6Prefix}:${subnet}:0001";
      serverAddress = "${cfg.dns.ipv6Prefix}:${subnet}:0002";
      zone = "/run/idr-mesh-dns/zones/${hash}/mesh.zone";
      namesZone = "/run/idr-mesh-dns/zones/${hash}/names.zone";
      clientMac = "02:00:00:00:00:01";
      serverMac = "02:00:00:00:00:02";
      alias = "idr-mesh-dns-${hash}";
    })
    meshServices;
  # The server inside the DNS namespace that refuses names the views do not
  # answer.
  refusingPort = 5300;
  firewall = (import ./dns-firewall.nix {inherit lib pkgs refusingPort;}) services;
  profiles = lib.mapAttrs (name: service:
    builtins.removeAttrs service ["hash"]
    // {clientFirewall = firewall.clients.${name};})
  services;
  # The zones of the services each workload reaches through a linked peer,
  # which that peer's netd writes.
  routed = lib.mapAttrs (name: service:
    lib.concatMapAttrs (_: link:
      lib.genAttrs link.reaches (route: let
        # An apply from the previous router can finish after a route moves.
        file = builtins.hashString "sha256" (builtins.toJSON [link.workload route]);
      in {
        router = link.workload;
        zone = "/run/idr-mesh-dns/zones/${services.${name}.hash}/routed-${file}.zone";
      }))
    service.links)
  meshServices;
  balance = zone: ''
    loadbalance weighted ${zone}.weights {
      reload 1s
    }
  '';
  corefile = pkgs.writeText "idr-mesh-Corefile" (
    lib.concatStrings (lib.mapAttrsToList (name: service:
      ''
        mesh:53 {
          bind ::
          errors
          view ${service.hash} {
            expr incidr(client_ip(), '${service.clientAddress}/128')
          }
          file ${service.zone} mesh {
            reload 1s
          }
          ${balance service.zone}
        }

        # The names that the workload declares for its peers. Other names fall through
        # and are refused, so that a workload with internet access asks its
        # next resolver. CoreDNS runs template before file, so forward hands
        # them to the refusing server below.
        .:53 {
          bind ::
          errors
          view ${service.hash} {
            expr incidr(client_ip(), '${service.clientAddress}/128')
          }
          file ${service.namesZone} . {
            reload 1s
            fallthrough
          }
          ${balance service.namesZone}
          forward . [::1]:${toString refusingPort}
        }
      ''
      + lib.concatStrings (lib.mapAttrsToList (route: through: ''
          ${route}.mesh:53 {
            bind ::
            errors
            view ${service.hash} {
              expr incidr(client_ip(), '${service.clientAddress}/128')
            }
            file ${through.zone} ${route}.mesh {
              reload 1s
            }
            ${balance through.zone}
          }
        '')
        routed.${name}))
    services)
    + ''
      .:${toString refusingPort} {
        bind ::1
        template IN ANY {
          rcode REFUSED
        }
      }
    ''
    + ''
      .:53 {
        bind ::
        errors
        template IN ANY {
          rcode REFUSED
        }
      }
    ''
  );
  nsswitch =
    pkgs.runCommand "idr-mesh-nsswitch.conf" {
      idrNssSource = config.environment.etc."nsswitch.conf".source;
    } ''
      ${lib.getExe pkgs.buildPackages.gawk} '
        /^[[:space:]]*hosts[[:space:]]*:/ { hosts = 1 }
        hosts { hosts = /\\$/; next }
        { print }
        END { print "hosts: files dns" }
      ' "$idrNssSource" > "$out"
    '';
  # The hosts of a workload without internet access: localhost and the
  # machine's own names, which mean the workload itself (NixOS's localhost
  # lines and the machine's `networking.hosts` in 127.0.0.0/24 and ::1). Any
  # other address leads nowhere in its namespace, and as the file comes
  # before the mesh resolver, its name would hide the mesh's.
  hosts = pkgs.writeText "idr-mesh-hosts" (''
      127.0.0.1 localhost
      ::1 localhost
    ''
    + lib.concatStrings (lib.mapAttrsToList (address: names: "${address} ${lib.concatStringsSep " " names}\n")
      (lib.filterAttrs (address: names: names != [] && (lib.hasPrefix "127.0.0." address || address == "::1")) config.networking.hosts)));
  # A workload with internet access, a gateway, reaches the machine's other
  # hosts too: the machine's /etc/hosts without loopback addresses outside
  # 127.0.0.0/24, where a bridge has its names.
  internetHosts =
    pkgs.runCommand "idr-mesh-internet-hosts" {
      idrHostsSource = config.environment.etc.hosts.source;
    } ''
      ${lib.getExe pkgs.buildPackages.gawk} '
        $1 ~ /^127\./ && $1 !~ /^127\.0\.0\./ { next }
        { print }
      ' "$idrHostsSource" > "$out"
    '';
  resolverFiles =
    lib.concatMapAttrs (name: service: let
      internet = meshServices.${name}.internet.enable;
      upstream = lib.optionals internet (lib.take 2 cfg.internet.nameservers);
    in {
      "${name}.hosts" =
        if internet
        then internetHosts
        else hosts;
      "${name}.conf" = pkgs.writeText "idr-mesh-resolv-${service.hash}.conf" (
        lib.concatMapStrings (address: "nameserver ${address}\n") ([service.serverAddress] ++ upstream)
      );
    })
    services;
  # Copy in place so the workload's bind mounts follow changes to both files,
  # including when it gains or loses internet access.
  copyResolv = "${lib.getExe' pkgs.coreutils "cp"} /etc/idr-mesh/resolv/%i.conf /etc/idr-mesh/resolv/%i.hosts /run/idr-mesh-resolv/";
  resolvServices = {
    "idr-mesh-resolv@" = {
      description = "Mesh DNS resolvers for %i";
      reloadTriggers = lib.attrValues resolverFiles;
      requires = ["systemd-tmpfiles-setup.service"];
      after = ["systemd-tmpfiles-setup.service"];
      # An instance stays when its workload leaves the configuration: a
      # deployment reloads every instance that it finds, and fails for one
      # that has stopped meanwhile. Its reload then has no file to copy.
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = copyResolv;
        ExecReload = "-${copyResolv}";
      };
    };
  };
  dnsServices = name: service: let
    namespace = "idr-mesh-netns@${name}.service";
    state = "/run/idr-mesh-dns-link/${name}/state.json";
    createLink = utils.escapeSystemdExecArgs [setupExe "dns-transport" "create-link" "--" name inventory state];
    marked = "${pkgs.coreutils}/bin/install -D --mode=0644 /dev/null /run/idr-mesh-steps/${name}/dns-link";
    unmarked = "${pkgs.coreutils}/bin/rm --force /run/idr-mesh-steps/${name}/dns-link";
    inventory = pkgs.writeText "idr-mesh-dns-${service.hash}.json" (builtins.toJSON {
      services.${name} = profiles.${name};
    });
  in
    lib.genAttrs (units name) (unit: let
      onChange = resolverAction name unit;
    in {
      environment.LD_LIBRARY_PATH = lib.mkDefault "${userNss}";
      wants = ["idr-mesh-resolv@${name}.service"];
      after = ["idr-mesh-resolv@${name}.service"];
      restartTriggers = lib.optional (onChange == "restart") resolverFiles."${name}.conf";
      reloadTriggers = lib.optional (onChange == "reload") resolverFiles."${name}.conf";
      serviceConfig = {
        BindReadOnlyPaths = [
          "/run/idr-mesh-resolv/${name}.conf:/etc/resolv.conf"
          "${nsswitch}:/etc/nsswitch.conf"
          "/run/idr-mesh-resolv/${name}.hosts:/etc/hosts"
        ];
        IPAddressAllow = ["${service.serverAddress}/128"];
      };
    })
    // {
      "idr-mesh-dns-link@${name}" = {
        description = "Mesh DNS link for ${name}";
        bindsTo = [namespace "idr-mesh-dns-netns.service"];
        after = [namespace "idr-mesh-dns-netns.service"];
        partOf = [namespace "idr-mesh-dns-netns.service"];
        # The workload needs its link, so any change, as of the inventory or
        # an update of nixpkgs, applies the link in place rather than restart it
        # with the workload. A new namespace still gets a new link.
        reloadIfChanged = true;
        unitConfig = {
          StopWhenUnneeded = true;
          StartLimitIntervalSec = 0;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # The file tells the workload's start that the link works; see
          # shared.nix. A reload that fails restarts the link.
          ExecStartPre = unmarked;
          ExecStart = createLink;
          ExecStartPost = marked;
          ExecReload = "${reloadStep} %n /run/idr-mesh-steps/${name}/dns-link ${createLink}";
          ExecStopPost = [
            unmarked
            (utils.escapeSystemdExecArgs [setupExe "dns-transport" "remove-link" "--" name inventory state])
          ];
          # A link that fails while the workload runs comes back by itself.
          Restart = "on-failure";
          RestartSec = "5s";
          RuntimeDirectory = "idr-mesh-dns-link/${name}";
          RuntimeDirectoryMode = "0700";
          CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_SYS_ADMIN" "CAP_DAC_OVERRIDE"];
          NoNewPrivileges = true;
          UMask = "0077";
        };
      };
    };
  uniqueField = field: let
    values = lib.mapAttrsToList (_: service: service.${field}) services;
  in
    builtins.length values == builtins.length (lib.unique values);
in {
  config = lib.mkIf cfg.enable {
    assertions =
      [
        {
          assertion = uniqueField "interface" && uniqueField "clientAddress";
          message = "Mesh DNS links must have distinct interface names and IPv6 subnets.";
        }
      ]
      ++ lib.concatLists (lib.mapAttrsToList (name: service:
        map (unit: let
          serviceConfig = config.systemd.services.${unit}.serviceConfig;
        in {
          assertion =
            resolverAction name unit
            != "reload"
            || toString (serviceConfig.ExecReload or "") != ""
            || (serviceConfig.Type or "") == "notify-reload";
          message = "Resolver changes should reload ${unit}, but it has no reload command: give it one, or set onResolversChange to restart.";
        }) (units name))
      meshServices);

    users.groups.${readerGroup} = {};
    systemd.tmpfiles.rules =
      [
        "d /run/nscd 0755 - - -"
        "d /run/idr-mesh-dns 0750 root ${readerGroup} -"
        # netd writes each workload's zone below from the peers it installed.
        "d /run/idr-mesh-dns/zones 0750 root ${readerGroup} -"
        "d /run/idr-mesh-resolv 0755 root root -"
      ]
      ++ lib.concatLists (lib.mapAttrsToList (name: service:
        # Empty weight files give equal odds until netd publishes the view.
          map (zone: "f ${zone}.weights 0644 root root -")
          ([service.zone service.namesZone] ++ map (r: r.zone) (lib.attrValues routed.${name})))
      services);
    environment.etc =
      {
        "idr-mesh/dns.json".text = builtins.toJSON {
          services = profiles;
          inherit routed;
        };
        "idr-mesh/dns-server.nft".source = firewall.server;
        "idr-mesh/Corefile".source = corefile;
      }
      // lib.mapAttrs' (file: source: lib.nameValuePair "idr-mesh/resolv/${file}" {inherit source;}) resolverFiles;

    systemd.services =
      lib.concatMapAttrs dnsServices services
      // resolvServices
      // lib.optionalAttrs config.services.nscd.enable {
        nscd.serviceConfig.RuntimeDirectoryPreserve = true;
      }
      // {
        idr-mesh-dns-netns = {
          description = "Mesh DNS network namespace";
          after = ["systemd-tmpfiles-setup.service"];
          restartTriggers = [firewall.server];
          # Every workload's DNS link is part of it: a change reconfigures the
          # namespace in place.
          reloadIfChanged = true;
          unitConfig.StopWhenUnneeded = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${setupExe} dns-transport create-dns /etc/idr-mesh/dns-server.nft";
            ExecReload = "${setupExe} dns-transport configure-dns /etc/idr-mesh/dns-server.nft";
            ExecStopPost = "${setupExe} dns-transport remove-dns";
            RuntimeDirectory = "idr-mesh-dns-netns";
            RuntimeDirectoryMode = "0700";
            RuntimeDirectoryPreserve = true;
            CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_SYS_ADMIN"];
            NoNewPrivileges = true;
          };
        };
        idr-mesh-dns = {
          description = "Mesh DNS resolver";
          environment.LD_LIBRARY_PATH = lib.mkDefault "${userNss}";
          bindsTo = ["idr-mesh-dns-netns.service"];
          requires = ["systemd-tmpfiles-setup.service"];
          after = ["idr-mesh-dns-netns.service" "systemd-tmpfiles-setup.service"];
          partOf = ["idr-mesh-dns-netns.service"];
          reloadTriggers = [corefile];
          unitConfig = {
            StartLimitIntervalSec = 0;
            StopWhenUnneeded = true;
          };
          serviceConfig = {
            Type = "exec";
            ExecStart = "${lib.getExe pkgs.coredns} -conf=/etc/idr-mesh/Corefile";
            ExecReload = "${lib.getExe' pkgs.coreutils "kill"} -USR1 $MAINPID";
            Restart = "on-failure";
            RestartSec = "5s";
            DynamicUser = true;
            Group = readerGroup;
            NetworkNamespacePath = "/run/idr-mesh-dns-netns/namespace";
            BindReadOnlyPaths = ["/run/idr-mesh-dns"];
            InaccessiblePaths = ["/run/nscd"];
            CapabilityBoundingSet = ["CAP_NET_BIND_SERVICE"];
            AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
            NoNewPrivileges = true;
            ProtectHome = true;
          };
        };
      };
  };
}
