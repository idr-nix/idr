# A site declares its customer selectors and the workloads reachable through
# them. Only the IPsec gateway consumes the IKE credentials. The generated peer
# module carries the attachment's addresses, permissions and mesh PSK source.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.ipsec;
  mesh = config.idr.mesh;
  t = import ./options.nix {inherit lib;};
  ip = import ./addresses.nix {inherit lib;};
  routing = lib.modules.importApply ./routing.nix top;
  sameFamily = a: b: lib.hasInfix ":" a == lib.hasInfix ":" b;
  inSelectors = subnets: address: lib.any (subnet: ip.contains subnet address) subnets;
  destinations = a: lib.filter (prefix: lib.any (sameFamily prefix) a.addresses) cfg.remoteSubnets;
  spec = a: {
    inherit (a) addresses inbound outbound outboundLocal;
    remoteCidrs =
      if a.remoteSubnets == null
      then destinations a
      else a.remoteSubnets;
  };
  sources = lib.filterAttrs (_: value: value != null) cfg.authentication;
  references = lib.mapAttrs (kind: _: config.idr.secrets."ipsec-${kind}") sources;
  secret = description:
    mkOption {
      inherit description;
      type = types.nullOr top.idr-lib.types.secretOrSource;
      default = null;
    };
  time = description: default:
    mkOption {
      inherit default description;
      type = types.strMatching "[0-9]+[smhd]?";
    };
  proposals = description:
    mkOption {
      inherit description;
      type = types.listOf (types.strMatching "[a-zA-Z0-9_-]+");
      default = [];
    };
  idOption = description:
    mkOption {
      inherit description;
      type = types.addCheck types.nonEmptyStr (s: builtins.match "[^[:cntrl:]*]+" s != null && !(lib.hasPrefix "%" s));
    };
  allAddresses = lib.concatMap (a: a.addresses) (lib.attrValues cfg.attachments);
  attachment = {
    config,
    name,
    ...
  }: let
    a = config;
  in {
    options = {
      addresses = mkOption {
        type = types.nonEmptyListOf t.address;
        description = "Stable private addresses to bind in the workload namespace.";
      };
      remoteSubnets = mkOption {
        type = types.nullOr (types.nonEmptyListOf t.network);
        default = null;
        description = "Workload-visible destination prefixes, optionally narrowing the site's protected customer networks.";
      };
      inbound = mkOption {
        type = t.rules;
        default = [];
        description = "Local destination ports the customer may connect to.";
      };
      outbound = mkOption {
        type = t.rules;
        default = [];
        description = "Customer destination ports the workload may connect to.";
      };
      outboundLocal = mkOption {
        type = t.rules;
        default = [];
        description = "Local source ports the workload may use to reach negotiated customer ports.";
      };
      failover = lib.mkEnableOption "active/standby ownership of this workload's private addresses across mesh machines";
      module = mkOption {
        type = types.deferredModule;
        readOnly = true;
        description = "Import into the attached workload's modular service.";
      };
    };
    config.module = {config, ...}: {
      imports = [top.self.modules.service.mesh mesh.peers.${name}.module routing];
      options.idr.ipsecAttachment.addresses = mkOption {
        type = types.listOf t.address;
        readOnly = true;
        description = "Assigned private addresses for services to bind and advertise.";
      };
      config = {
        idr.mesh.id = lib.mkDefault name;
        idr.mesh.singleton.enable = lib.mkIf a.failover true;
        idr.ipsecAttachment.addresses = a.addresses;
        idr.ipsecRouting.attachment = spec a // {gatewayId = mesh.id;};
        assertions = [
          {
            assertion = config.idr.mesh.id == name;
            message = "IPsec attachment ${name} may only be imported by that mesh service.";
          }
          {
            assertion = config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
            message = "The IPsec attachment for ${name} must run in the IPsec gateway's mesh cluster.";
          }
        ];
      };
    };
  };
in {
  _class = "service";
  key = toString ./gateway.nix;
  imports = [top.self.modules.service.mesh routing];

  options.idr.ipsec = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Run this service as a site-to-site IPsec gateway.";
    };
    localAddress = mkOption {
      type = types.nullOr t.address;
      default = null;
      description = "Local IKE address. By default strongSwan uses the route to the peer.";
    };
    remoteAddresses = mkOption {
      type = types.nonEmptyListOf t.address;
      description = "Permitted external IKE endpoints.";
    };
    localId = idOption "Local IKE identity shared with the customer.";
    remoteId = idOption "Required customer IKE identity.";
    localSubnets = mkOption {
      type = types.nonEmptyListOf t.network;
      description = "Customer-visible protected workload prefixes negotiated in the CHILD_SA.";
    };
    remoteSubnets = mkOption {
      type = types.nonEmptyListOf t.network;
      description = "Customer-side protected prefixes negotiated in the CHILD_SA.";
    };
    authentication = {
      psk = secret "Pre-shared IKE key, as a runtime secret reference or source.";
      certificate = secret "Local PEM certificate or certificate chain for mutual public-key authentication.";
      privateKey = secret "Private key matching the local certificate.";
      ca = secret "Trusted CA for verifying the customer's certificate chain.";
    };
    ikeProposals = proposals "Permitted IKE proposals, or strongSwan's defaults when empty.";
    espProposals = proposals "Permitted ESP proposals, or strongSwan's defaults when empty.";
    ikeRekeyTime = time "Interval between IKE rekeys." "4h";
    childRekeyTime = time "Interval between ESP rekeys." "1h";
    dpdDelay = time "Dead peer detection interval." "30s";
    initiate = mkOption {
      type = types.bool;
      default = true;
      description = "Initiate the site tunnel when active and reconnect after peer loss.";
    };
    forceEncapsulation = lib.mkEnableOption "UDP encapsulation of ESP even without detected NAT";
    ha.enable = lib.mkEnableOption "active/standby IPsec gateway failover";
    attachments = mkOption {
      type = types.attrsOf (types.submodule attachment);
      default = {};
      description = "Workloads permitted through this site, indexed by their mesh service IDs.";
    };
    credentials = mkOption {
      type = types.attrsOf types.str;
      readOnly = true;
      internal = true;
    };
    credentialTargets = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      internal = true;
    };
    credentialStartTargets = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      internal = true;
    };
  };

  config = lib.mkIf cfg.enable {
    # The main unit owns the normal mesh workload lifecycle. Only its
    # dedicated network helpers need privileges in either namespace.
    process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
    systemd.service.serviceConfig.DynamicUser = true;
    idr.secrets-source = lib.mapAttrs' (kind: s: lib.nameValuePair "ipsec-${kind}" s) sources;
    idr.ipsec = {
      credentials = lib.mapAttrs (_: ref: toString ref.path) references;
      credentialTargets = lib.unique (map (ref: ref.reloadTarget) (lib.attrValues references));
      credentialStartTargets = lib.unique (map (ref: ref.restartTarget) (lib.attrValues references));
    };
    idr.ipsecRouting.gateway.attachments = lib.mapAttrs (_: spec) cfg.attachments;
    idr.mesh.singleton = lib.mkIf cfg.ha.enable {
      enable = true;
      outerPeers = cfg.remoteAddresses;
      outerAddresses = lib.optional (cfg.localAddress != null) cfg.localAddress;
      units = ["idr-ipsec-vpn-${config.systemd.unitName}"];
      readyFile = lib.mkIf cfg.initiate "/run/idr-ipsec/${config.systemd.unitName}/ready";
      readyMaxAgeSeconds = lib.mkIf cfg.initiate 10;
    };
    assertions = [
      {
        assertion = lib.attrNames sources == ["psk"] || lib.attrNames sources == ["ca" "certificate" "privateKey"];
        message = "An IPsec gateway needs either a runtime PSK or a certificate, its private key, and the customer CA.";
      }
      {
        assertion = lib.all (id: t.meshId.check id && id != mesh.id && mesh.peers ? ${id} && mesh.peers.${id}.psk != null) (lib.attrNames cfg.attachments);
        message = "Each IPsec attachment must name a different, declared WireGuard peer in the IPsec gateway's mesh cluster.";
      }
      {
        assertion = lib.allUnique (map ip.normalized allAddresses);
        message = "Each IPsec workload address must belong to exactly one attachment on the site.";
      }
      {
        assertion = lib.all (inSelectors cfg.localSubnets) allAddresses;
        message = "Each workload address needs a local traffic selector.";
      }
      {
        assertion = cfg.localAddress == null || lib.all (sameFamily cfg.localAddress) cfg.remoteAddresses;
        message = "A fixed local IKE endpoint needs all remote endpoints in the same address family.";
      }
      {
        assertion = lib.all (a: lib.all (network: !(lib.any (ip.contains network) allAddresses)) (spec a).remoteCidrs) (lib.attrValues cfg.attachments);
        message = "Private workload addresses and workload-visible customer destinations must be disjoint.";
      }
      {
        assertion = lib.all (a: (spec a).remoteCidrs != [] && lib.all (net: lib.any (prefix: ip.contains prefix net) (destinations a)) (spec a).remoteCidrs) (lib.attrValues cfg.attachments);
        message = "Each IPsec attachment needs reachable customer prefixes of a matching family.";
      }
    ];
  };
}
