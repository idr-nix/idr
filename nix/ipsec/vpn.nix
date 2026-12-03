# A single IKE socket pair serves the host. Each active IPsec gateway loads its own
# connection over VICI and moves a host-created XFRM interface into its mesh
# namespace. Keys and kernel security associations stay on the host.
_top: {
  config,
  lib,
  pkgs,
  ...
}: let
  physical = import ../preset/network/units.nix {inherit config lib;};
  firewall =
    if physical.enabled
    then "idr-physical-firewall.service"
    else "nftables.service";
  collect = name: service:
    lib.optionalAttrs (service.idr.ipsec.enable or false) {
      ${name} = service.idr.ipsec // {mesh = service.idr.mesh;};
    }
    // lib.concatMapAttrs (child: collect (lib.concatStringsSep "-" (lib.filter (part: part != "") [name child]))) service.services;
  sites = lib.concatMapAttrs collect config.system.services;
  ip = import ./addresses.nix {inherit lib;};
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
  charonConfig = pkgs.writeText "idr-ipsec-strongswan.conf" ''
    swanctl {
      socket = unix:///run/idr-ipsec/charon.vici
    }
    charon {
      load = random nonce x509 revocation constraints pubkey pkcs1 pkcs7 pkcs8 pem openssl gmp kdf mgf1 drbg kernel-netlink socket-default vici
      install_routes = no
      plugins {
        vici {
          socket = unix:///run/idr-ipsec/charon.vici
        }
      }
    }
  '';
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
  siteUnit = name: site: let
    profile = pkgs.writeText "idr-ipsec-${name}.json" (builtins.toJSON {
      inherit name;
      inherit (site) localAddress remoteAddresses localId remoteId localSubnets remoteSubnets credentials ikeProposals espProposals ikeRekeyTime childRekeyTime dpdDelay initiate forceEncapsulation;
      ifId = interfaceId name;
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
      serviceConfig = {
        Type = "exec";
        RuntimeDirectory = "idr-ipsec/${name}";
        RuntimeDirectoryMode = "0700";
        ExecStart = "${controller} run ${profile}";
        ExecReload = "${controller} reload ${profile}";
        ExecStopPost = "${controller} stop ${profile}";
        Restart = "on-failure";
        RestartSec = "2s";
        UMask = "0077";
        CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_SYS_ADMIN" "CAP_DAC_OVERRIDE"];
        NoNewPrivileges = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ReadWritePaths = ["/run/idr-ipsec"];
        RestrictAddressFamilies = ["AF_NETLINK" "AF_UNIX" "AF_INET" "AF_INET6"];
      };
    });
in {
  key = toString ./vpn.nix;
  config = lib.mkIf (config.idr.mesh.enable && sites != {}) {
    assertions = [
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
          environment.STRONGSWAN_CONF = charonConfig;
          # If charon restarts, the active site controllers reload their own
          # credentials and connections, including responder-only profiles.
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = {
            RuntimeDirectory = "idr-ipsec";
            RuntimeDirectoryMode = "0700";
            RuntimeDirectoryPreserve = "yes";
            ExecStart = "${pkgs.strongswan}/sbin/charon-systemd";
            Type = "notify";
            Restart = "on-failure";
            RestartSec = "1s";
            UMask = "0077";
            CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_NET_BIND_SERVICE" "CAP_NET_RAW"];
            NoNewPrivileges = true;
            ProtectHome = true;
            ProtectSystem = "strict";
            RestrictAddressFamilies = ["AF_NETLINK" "AF_UNIX" "AF_INET" "AF_INET6"];
          };
        };
      };
  };
}
