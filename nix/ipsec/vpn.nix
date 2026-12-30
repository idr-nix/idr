# A single IKE socket pair serves the host. Each active IPsec gateway loads its own
# connection over VICI and moves a host-created XFRM interface into its mesh
# namespace. Keys and kernel security associations stay on the host.
top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  inherit (top.idr-lib) hardening;
  physical = config.idr.network.physical.units;
  firewall =
    if physical.enabled
    then "idr-physical-firewall.service"
    else "nftables.service";
  collect = name: service:
    lib.optionalAttrs (service.idr.ipsec.enable or false) {
      ${name} =
        service.idr.ipsec
        // {
          mesh = service.idr.mesh;
          metrics = service.idr.telemetry.metrics.ipsec.file or null;
        };
    }
    // lib.concatMapAttrs (child: collect (lib.concatStringsSep "-" (lib.filter (part: part != "") [name child]))) service.services;
  sites = lib.concatMapAttrs collect config.system.services;
  inherit (top.idr-lib) ip;
  # The host-side fencing rules identify packets by the two outer IPs. The
  # IKE identity is inside the exchange and native ESP only carries an SPI.
  outerOverlap = a: b:
    (a.localAddress == null || b.localAddress == null || ip.normalized a.localAddress == ip.normalized b.localAddress)
    && lib.any (peer:
      (a.localAddress == null || family a.localAddress == family peer)
      && (b.localAddress == null || family b.localAddress == family peer)
      && lib.elem (ip.normalized peer) (map ip.normalized b.remoteAddresses))
    a.remoteAddresses;
  ambiguous = lib.filterAttrs (name: site: site.ha.enable && lib.any (other: other != name && outerOverlap site sites.${other}) (lib.attrNames sites)) sites;
  foreignAttachments = lib.filterAttrs (_: site: let
    cluster =
      if site.mesh.etcd == null
      then config.idr.mesh.defaultEtcd
      else site.mesh.etcd;
  in
    lib.any (id: let
      other = site.mesh.peers.${id}.etcd or null;
    in
      other != null && other != cluster) (lib.attrNames site.attachments))
  sites;
  # IDs have local significance only, including on replicas of one site.
  interfaceId = name: "0x1" + builtins.substring 0 7 (builtins.hashString "sha256" name);
  identitySet = pkgs.writeText "idr-ipsec-identities.json" (builtins.toJSON (lib.mapAttrs (_: site: {
      inherit (site) localId remoteId;
      psk = site.credentials ? psk;
    })
    sites));
  clearXfrm =
    pkgs.runCommandCC "idr-ipsec-clear-xfrm" {
      nativeBuildInputs = [pkgs.pkg-config];
      buildInputs = [pkgs.libnl];
    } ''
      mkdir -p "$out/bin"
      $CC -Wall -Wextra -Werror ${./vpn/clear-xfrm.c} -o "$out/bin/idr-ipsec-clear-xfrm" \
        $(pkg-config --cflags --libs libnl-xfrm-3.0)
    '';
  controller = "${lib.getExe (pkgs.callPackage ./controller {})} vpn";
  buildController = lib.getExe (pkgs.buildPackages.callPackage ./controller {});
  settings = import ./settings.nix {inherit lib;};
  daemonSettings = config.idr.ipsec.daemon.settings;
  socket = "unix:///run/idr-ipsec/charon.vici";
  # charon-systemd reads its own section before the charon section.
  integration = {
    load = "random nonce x509 revocation constraints pubkey pkcs1 pkcs7 pkcs8 pem openssl gmp kdf mgf1 drbg kernel-netlink socket-default vici";
    install_routes = false;
    plugins.vici.socket = socket;
  };
  charonConfig = pkgs.writeText "idr-ipsec-strongswan.conf" (settings.render (lib.recursiveUpdate daemonSettings {
    swanctl.socket = socket;
    charon = integration;
    charon-systemd = integration;
  }));
  daemonConfigPath = "idr-ipsec/strongswan.conf";
  daemon = "idr-ipsec-charon.service";
  family = address:
    if lib.hasInfix ":" address
    then "ip6"
    else "ip";
  inputRules = lib.concatStrings (lib.mapAttrsToList (_: site:
    lib.concatMapStrings (remote: let
      af = family remote;
      local = lib.optionalString (site.localAddress != null) " ${af} daddr ${site.localAddress}";
      peer = "${af} saddr ${remote}${local}";
    in
      lib.optionalString (site.localAddress == null || family site.localAddress == af) ''
        ${peer} udp dport { 500, 4500 } accept
        ${peer} meta l4proto esp accept
      '')
    site.remoteAddresses)
  sites);
  transport = ''
    chain input {
      type filter hook input priority filter - 15; policy accept;
      ${inputRules}
      udp dport { 500, 4500 } drop
      meta l4proto esp drop
    }
  '';
  # VICI takes every value as a string or a list of strings.
  vici = lib.mapAttrs (_: value:
    if builtins.isList value
    then map settings.string value
    else settings.string value);
  siteUnit = name: site: let
    profile = pkgs.writeText "idr-ipsec-${name}.json" (builtins.toJSON {
      inherit name;
      inherit (site) metrics localAddress remoteAddresses localId remoteId localSubnets remoteSubnets credentials ikeProposals espProposals ikeRekeyTime childRekeyTime dpdDelay initiate forceEncapsulation;
      ifId = interfaceId name;
      connectionSettings = vici site.swanctl.connection;
      childSettings = vici site.swanctl.child;
    });
    netns = "idr-mesh-netns@${name}.service";
    owner =
      if site.ha.enable
      then "idr-mesh-active@${name}.target"
      else "${name}.service";
  in
    lib.nameValuePair "idr-ipsec-vpn-${name}" (physical.service {
      description = "IPsec connection for mesh IPsec gateway ${name}";
      wantedBy = [owner];
      wants = [daemon] ++ site.credentialStartTargets;
      bindsTo = [netns firewall];
      after = [daemon netns firewall] ++ site.credentialStartTargets ++ site.credentialTargets;
      partOf = [netns owner firewall];
      path = [pkgs.iproute2 pkgs.openssl clearXfrm];
      unitConfig = {
        ReloadPropagatedFrom = site.credentialTargets;
        StartLimitIntervalSec = 0;
      };
      serviceConfig = hardening.network {
        Type = "exec";
        RuntimeDirectory = ["idr-ipsec/${name}"] ++ lib.optional (site.metrics != null) (lib.removePrefix "/run/" (dirOf site.metrics));
        RuntimeDirectoryMode = "0700";
        ExecStart = "${controller} run ${profile}";
        ExecReload = "${controller} reload ${profile}";
        ExecStopPost = "${controller} stop ${profile}";
        Restart = "on-failure";
        RestartSec = "2s";
        DynamicUser = false;
        CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_SYS_ADMIN" "CAP_DAC_OVERRIDE"];
        # ip -n enters the gateway's network namespace and remounts sysfs.
        RestrictNamespaces = "mnt net";
        SystemCallFilter = ["@system-service" "@mount"];
        ReadWritePaths = ["/run/idr-ipsec"];
      };
    });
in {
  key = toString ./vpn.nix;
  imports = [top.self.modules.nixos.network];
  options.idr.ipsec.daemon.settings = lib.mkOption {
    type = settings.type;
    default = {};
    description = ''
      strongswan.conf settings of the host's IKE daemon, which serves every IPsec
      gateway of the machine. A change reloads the daemon, so settings that
      strongSwan reads only at start apply at its next restart. IDR owns the VICI
      socket, route installation, IKE ports, plugin list and `rdn_matching`.
    '';
  };
  config = lib.mkIf (config.idr.mesh.enable && sites != {}) (lib.mkMerge [
    {
      assertions = [
        {
          assertion = let
            # The identity check keeps PSK sites apart under strongSwan's
            # default DN matching.
            reserved = [["socket"] ["load"] ["load_modular"] ["install_routes"] ["port"] ["port_nat_t"] ["rdn_matching"] ["plugins" "vici" "socket"] ["plugins" "kernel-netlink" "install_routes_xfrmi"]];
          in
            !(lib.hasAttrByPath ["swanctl" "socket"] daemonSettings)
            && lib.all (ns: lib.all (path: !(lib.hasAttrByPath ([ns] ++ path) daemonSettings)) reserved) ["charon" "charon-systemd"];
          message = "idr.ipsec.daemon.settings must leave the VICI socket, route installation, UDP ports 500 and 4500, the plugin list and rdn_matching to IDR.";
        }
        {
          assertion = !config.services.strongswan.enable && !config.services.strongswan-swanctl.enable;
          message = "IDR IPsec gateways own the host's IKE ports. Disable the host strongSwan service before enabling a gateway.";
        }
        {
          assertion = physical.enabled || config.networking.nftables.enable;
          message = "IDR IPsec gateways require networking.nftables.enable for their peer-specific host firewall.";
        }
        {
          assertion = lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.17";
          message = "IPsec gateways need Linux 6.17 or later for per-interface IPv6 forwarding.";
        }
        {
          assertion = lib.allUnique (map interfaceId (lib.attrNames sites));
          message = "IPsec gateway unit names have colliding XFRM interface identifiers. Rename one of the services.";
        }
        {
          assertion = ambiguous == {};
          message = "Each HA IPsec gateway must own its IKE endpoint pair independently of other sites on this host. Overlapping gateways: ${lib.concatStringsSep ", " (lib.attrNames ambiguous)}.";
        }
        {
          assertion = foreignAttachments == {};
          message = "IPsec attachments require a WireGuard peer in the IPsec gateway's own mesh cluster. Check the peers of: ${lib.concatStringsSep ", " (lib.attrNames foreignAttachments)}.";
        }
      ];
      boot.kernelModules = ["xfrm_interface" "esp4" "esp6" "ip6_tunnel"];
      environment.systemPackages = [pkgs.strongswan];
      environment.etc."strongswan.conf".source = lib.mkDefault charonConfig;
      environment.etc.${daemonConfigPath}.source = charonConfig;
      idr.secrets-reloads = lib.concatLists (lib.mapAttrsToList (name: site:
        map (target: {
          inherit target;
          service = "idr-ipsec-vpn-${name}";
        })
        site.credentialTargets)
      sites);
      # Reject the inventory during the system build. Changing one site's
      # identities must not restart another site's IKE or established CHILD_SAs.
      environment.etc."idr-ipsec/identities.json".source = pkgs.runCommand "idr-ipsec-validated-identities.json" {} ''
        ${buildController} vpn identities ${identitySet}
        cp ${identitySet} "$out"
      '';
      networking.firewall.extraInputRules = lib.mkIf (!physical.enabled) inputRules;
      idr.network.physical = lib.mkIf physical.enabled {
        extraInputRules = inputRules;
        tables.idr_ipsec_transport = transport;
        reservedPorts = [
          {
            proto = "udp";
            port = 500;
          }
          {
            proto = "udp";
            port = 4500;
          }
        ];
      };
      # Even a machine that opens a wider set of UDP ports can only serve IKE
      # and ESP from its configured peers. Run before conntrack's established
      # shortcut so removing an endpoint takes effect immediately.
      networking.nftables.tables.idr_ipsec_transport = lib.mkIf (!physical.enabled) {
        family = "inet";
        content = transport;
      };
      systemd.services =
        lib.mapAttrs' siteUnit sites
        // {
          idr-ipsec-charon = physical.service {
            description = "IKEv2 daemon for IDR IPsec gateways";
            wants = ["network-online.target"];
            bindsTo = [firewall];
            partOf = [firewall];
            after = ["network-online.target" firewall "systemd-modules-load.service"];
            environment.STRONGSWAN_CONF = "/etc/${daemonConfigPath}";
            reloadTriggers = [charonConfig];
            # If charon restarts, the active site controllers reload their own
            # credentials and connections, including responder-only profiles.
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = hardening.network {
              RuntimeDirectory = "idr-ipsec";
              RuntimeDirectoryMode = "0700";
              RuntimeDirectoryPreserve = "yes";
              ExecStart = "${pkgs.strongswan}/sbin/charon-systemd";
              ExecReload = "${pkgs.strongswan}/bin/swanctl --uri ${socket} --reload-settings";
              Type = "notify";
              Restart = "on-failure";
              RestartSec = "1s";
              DynamicUser = false;
              CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_NET_BIND_SERVICE" "CAP_NET_RAW"];
              # Charon sets ownership of its VICI socket and drops startup capabilities.
              SystemCallFilter = hardening.systemCallFilter ++ ["@chown" "capset"];
            };
          };
        };
    }
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry = {
        sources.idr-ipsec.units = [daemon];
        # Each site's connection works for its gateway's service.
        helperUnits = lib.mapAttrs (name: _: ["idr-ipsec-vpn-${name}.service"]) sites;
      };
    })
  ]);
}
