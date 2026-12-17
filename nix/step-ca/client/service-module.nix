# Certificates that a mesh workload gets from step-ca while it runs. A unit of
# the workload asks for them by ACME, as step-ca validates the workload's mesh
# address, and renews them. The machine's module makes their directories and
# tells the files' followers.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.certificates;
  inherit (config.idr) secrets;
  mesh = config.idr.mesh;
  owner = config.systemd.unitName;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  request = import ../request.nix {inherit lib;};
  parts = import ./parts.nix {inherit top lib;};
  certificates = parts.list owner cfg;
  word = types.strMatching "[a-z0-9]([a-z0-9-]*[a-z0-9])?";
  keep = pkgs.writers.writeNu "idr-certificates" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.lego pkgs.openssl pkgs.iproute2 pkgs.coreutils])];
  } (builtins.readFile ./keep.nu);
  held = "/run/${parts.unit owner}/held.prom";
  settings = pkgs.writers.writeJSON "${parts.unit owner}.json" {
    directory = parts.directory owner;
    metrics = held;
    certificates =
      map (it: let
        authority = cfg.${it.authority};
      in {
        inherit (it) key directory;
        url = "https://${authority.id}.mesh:${toString authority.port}/acme/${parts.provisioner mesh.id it.key it.certificate}/directory";
        root = "${authority.rootCertificate}";
        port = authority.challengePort;
        # Any other makes it ask again.
        request = parts.request it.certificate // {inherit (authority) id;};
      })
      certificates;
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.mesh top.self.modules.service.telemetry];

  options.idr.certificates = mkOption {
    default = {};
    description = ''
      The authorities of `modules.service.step-ca` that this workload gets
      certificates from, by a name of its own for each. The machine imports
      `modules.nixos.certificates`.
    '';
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: let
      authority = name;
      given = config;
    in {
      options = {
        id = mkOption {
          type = types.strMatching "[0-9a-f]{12}";
          description = "Mesh ID of the step-ca service.";
        };
        psk = mkOption {
          type = top.idr-lib.types.secretSource;
          description = "Source of the mesh PSK that the workload shares with step-ca. Both machines read it.";
        };
        rootCertificate = mkOption {
          type = types.path;
          example = lib.literalExpression ''top.config.idr.secrets."root-<id>".certificate.caBundle'';
          description = "PEM file with the root certificates that step-ca's certificates lead to.";
        };
        port = mkOption {
          type = types.port;
          default = 9000;
          description = "The step-ca service's `idr.step-ca.port`.";
        };
        challengePort = mkOption {
          type = types.port;
          default = 80;
          description = "The step-ca service's `idr.step-ca.challengePort`, on which the workload answers while it asks for a certificate.";
        };
        issue = mkOption {
          default = {};
          example = lib.literalExpression ''{drain.client.commonName = "blue:drain"; drain-https.domains = ["dddddddddddd.mesh"];}'';
          description = "The certificates, by name. Each can be given to an option that takes a certificate, or its files to those that take secrets.";
          type = types.attrsOf (types.submodule ({name, ...}: let
            file = which: description:
              mkOption {
                type = types.raw;
                readOnly = true;
                default = secrets.${parts.secret "${authority}-${name}" which};
                defaultText = lib.literalMD "the file that the workload keeps";
                description = "${description} A secret of the machine.";
              };
          in {
            options =
              request.options
              // {
                cert = file "cert" "The certificate and those that lead to the root, in PEM format.";
                certKey = file "certKey" "The private key in PEM format.";
                certPem = file "certPem" "The certificates and the private key in one PEM file.";
              };
          }));
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Module for the step-ca service to import. It declares this workload as its peer and the certificates that the workload gets.";
        };
      };
      config.module = ca @ {...}: {
        assertions = [
          {
            assertion = ca.config.idr.mesh.id == given.id && ca.config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
            message = "The service ${toString ca.config.idr.mesh.id} imports idr.certificates.${authority}.module of service ${mesh.id}, which is for the step-ca service ${given.id} in mesh ${toString mesh.ipv6Prefix}.";
          }
          {
            assertion = ca.config.idr.step-ca.port == given.port && ca.config.idr.step-ca.challengePort == given.challengePort;
            message = "idr.certificates.${authority} of service ${mesh.id} needs the port and the challengePort of step-ca: ${toString ca.config.idr.step-ca.port} and ${toString ca.config.idr.step-ca.challengePort}.";
          }
        ];
        idr.mesh.peers.${mesh.id} = {
          psk = top.idr-lib.secretSourceOf mesh.peers.${given.id}.psk;
          inbound.step-ca = {
            proto = "tcp";
            inherit (given) port;
          };
        };
        idr.step-ca.certificates = lib.mapAttrs' (name: it:
          lib.nameValuePair (parts.provisioner mesh.id "${authority}-${name}" it) (parts.request it // {service = mesh.id;}))
        given.issue;
      };
    }));
  };

  config = lib.mkIf (certificates != []) {
    assertions =
      map (it: {
        assertion = word.check it.authority && word.check it.name;
        message = "idr.certificates.${it.authority}.issue.${it.name}: name authorities and certificates with lowercase letters, digits and dashes.";
      })
      certificates
      ++ map (it: {
        assertion = it.certificate.domains != [] || it.certificate.uris != [] || it.certificate.client != null;
        message = "idr.certificates.${it.authority}.issue.${it.name}: set its domains, uris or client.";
      })
      certificates
      ++ [
        {
          assertion = lib.allUnique (map (it: it.key) certificates);
          message = "idr.certificates: an authority's name and a certificate's, joined by a dash, must be unique in the service.";
        }
      ];
    idr.mesh.peers = lib.mapAttrs' (_: authority:
      lib.nameValuePair authority.id {
        inherit (authority) psk;
        inbound.challenge = {
          proto = "tcp";
          port = authority.challengePort;
        };
      })
    cfg;
    idr.secrets = lib.listToAttrs (lib.concatMap (it:
      lib.mapAttrsToList (which: path:
        lib.nameValuePair (parts.secret it.key which) {
          inherit path;
          inherit (it) group;
        })
      it.files)
    certificates);
    idr.secrets-certificates = lib.listToAttrs (map (it: lib.nameValuePair "certificates-${it.key}" it.files.cert) certificates);
    idr.mesh.units = ["certificates"];
    idr.telemetry = {
      metrics.certificates = {
        format = "prometheus";
        file = held;
      };
      # A deployment does not fail for a certificate that step-ca has yet to give.
      alerts.idr-certificates.rules.IdrCertificateMissing = lib.mapAttrsRecursive (_: lib.mkDefault) {
        expr = ''idr_certificate_held{source="${owner}"} == 0'';
        for = "15m";
        annotations.summary = "{{ $labels.source }} on {{ $labels.machine }} lacks the requested certificate {{ $labels.certificate }}. See the journal of ${parts.unit owner}.service.";
      };
    };
    # A program that reads its certificate once when it starts finds it there.
    systemd.service.after = ["${parts.unit owner}.service"];
    systemd.services.certificates = {
      description = "Certificates of ${owner}";
      # Also with each deployment. It succeeds while step-ca gives none, as
      # step-ca's machine may be deployed later.
      wantedBy = ["multi-user.target"];
      after = ["systemd-tmpfiles-resetup.service"];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = top.idr-lib.hardening.network {
        Type = "exec";
        DynamicUser = false;
        # The workload's start waits for this part alone.
        ExecStartPre = lib.mkAfter ["${keep} --wait ${settings}"];
        ExecStart = "${keep} ${settings}";
        # The first part ends after a minute and a half and the attempt that it
        # is at, of up to a minute.
        TimeoutStartSec = 180;
        Restart = "on-failure";
        RestartSec = 10;
        User = "root";
        CapabilityBoundingSet = ["CAP_NET_BIND_SERVICE"];
        # Without Unix sockets, through which any process of root can have
        # systemd act for it.
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK"];
        ReadWritePaths = [(parts.directory owner)];
        RuntimeDirectory = parts.unit owner;
        RuntimeDirectoryPreserve = true;
        UMask = "0027";
      };
    };
    systemd.timers.certificates = {
      wantedBy = ["${owner}.service"];
      partOf = ["${owner}.service"];
      timerConfig = {
        OnCalendar = "hourly";
        RandomizedDelaySec = "50min";
      };
    };
  };
}
