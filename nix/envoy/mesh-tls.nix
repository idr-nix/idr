# A mesh certificate for Envoy, and the validation of peers by their SPIFFE
# IDs, for the listeners and clusters that verify each other within the mesh
# or by a SPIFFE bundle map of another origin.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.envoy.meshTls;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  typed = type: {"@type" = "type.googleapis.com/${type}";};
  bundles = "/run/idr-mesh/trust/spiffe.json";
  # Secrets from files that change in place: Envoy reads them again when
  # their directory changes.
  sds = name: directory: secret: {
    inherit name;
    sds_config = {
      resource_api_version = "V3";
      path_config_source =
        {
          path = toString (pkgs.writeText "idr-envoy-${name}.json" (builtins.toJSON {
            resources = [(typed "envoy.extensions.transport_sockets.tls.v3.Secret" // {inherit name;} // secret)];
          }));
        }
        // lib.optionalAttrs (directory != null) {watched_directory.path = directory;};
    };
  };
  # A map in the store never changes, and its directory is not watched.
  validation = map: key: let
    directory =
      if lib.hasPrefix "${builtins.storeDir}/" map
      then null
      else dirOf map;
  in
    sds "mesh-spiffe-${key}" directory {
      validation_context.custom_validator_config = {
        name = "envoy.tls.cert_validator.spiffe";
        # The SDS file stays the same when the map changes: the map's own
        # directory makes Envoy read it again.
        typed_config =
          typed "envoy.extensions.transport_sockets.tls.v3.SPIFFECertValidatorConfig"
          // {
            trust_bundles =
              {filename = map;}
              // lib.optionalAttrs (directory != null) {watched_directory.path = directory;};
          };
      };
    };
  bundleSteps = lib.getExe (pkgs.writers.writeNuBin "idr-envoy-mesh-bundle" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [systemdPackage])];
  } (builtins.readFile ./mesh-bundle.nu));
in {
  _class = "service";
  key = toString ./mesh-tls.nix;

  options.idr.envoy = mkOption {
    type = types.submodule {
      options.meshTls = {
        enable = lib.mkEnableOption ''
          a mesh certificate for Envoy, with the SPIFFE ID `identity`, which
          the service's `idr.mesh.tls.caSecret` issues. Listeners and
          clusters present `certificate` and verify peers with `validation`'';
        spiffe = mkOption {
          type = types.str;
          default = "envoy";
          description = "Path of Envoy's SPIFFE ID.";
        };
        identity = mkOption {
          type = types.str;
          readOnly = true;
          default = "spiffe://${config.idr.mesh.id}.mesh/${cfg.spiffe}";
          defaultText = lib.literalMD "`spiffe://<mesh ID>.mesh/<spiffe>`";
          description = "Envoy's SPIFFE ID, by which a peer admits it.";
        };
        bundles = mkOption {
          type = types.str;
          readOnly = true;
          default = bundles;
          description = ''
            The mesh's SPIFFE bundle map, with the authorities of the peers
            that the service trusts, each for its trust domain
            `<peer ID>.mesh`: a map for `validation`.
          '';
        };
        certificate = mkOption {
          type = types.raw;
          readOnly = true;
          default = sds "mesh-certificate" "/run/idr-mesh/tls" {
            tls_certificate = {
              certificate_chain.filename = config.idr.mesh.tls.certificates.envoy.cert;
              private_key.filename = config.idr.mesh.tls.certificates.envoy.key;
            };
          };
          defaultText = lib.literalMD "an SDS secret configuration";
          description = ''
            Envoy's mesh certificate, for a TLS context's
            `tls_certificate_sds_secret_configs`. Envoy follows its
            renewals.
          '';
        };
        validation = mkOption {
          type = types.raw;
          readOnly = true;
          default = validation;
          defaultText = lib.literalMD "a function of a bundle map's path and a key";
          description = ''
            Validation of a peer's certificate against the authorities of
            the trust domain of its first URI, for a TLS context's
            `validation_context_sds_secret_config`. It is a function of the
            path of a SPIFFE bundle map, as `bundles`, and a key. Envoy
            follows a changed map outside the store. A listener that several
            services reach also distinguishes them by their source, as the
            Envoy guide's mesh certificates show.

            Envoy refuses a map while it lists no trust domain, as the
            mesh's before any peer's authority is known. Envoy keeps the
            refused secret, and refuses the whole of a resource created
            later that shares it. Give each listener and cluster a key of its
            own that follows its configuration, such as a hash of it. Then
            one that a deployment creates or changes reads the map anew.

            With `enable` and the mesh's map, list `ca` in a peer's `shared`
            exactly when it is in its `trust`. Envoy restarts when the map
            gains its first trust domain or loses its last. Without `enable`
            nothing restarts it.
          '';
        };
      };
    };
  };

  config = lib.mkIf (cfg.enable && config.idr.mesh.enable) {
    assertions = let
      # The map has the authority of every peer whose `ca` the service
      # trusts, and a reload follows a change of the shared values that it
      # reads: each change of the map reloads Envoy when the two agree.
      mismatched = lib.attrNames (lib.filterAttrs (_: peer: lib.elem "ca" peer.trust != lib.elem "ca" peer.shared) config.idr.mesh.peers);
      restarts = "idr.envoy.meshTls of service ${config.idr.mesh.id} restarts Envoy at a reload for a changed shared value when the mesh's SPIFFE bundle map gains its first trust domain or loses its last";
    in [
      {
        assertion = config.idr.mesh.tls.caSecret != null;
        message = "idr.envoy.meshTls of service ${config.idr.mesh.id} needs idr.mesh.tls.caSecret, which issues Envoy's mesh certificate.";
      }
      {
        assertion = config.idr.mesh.reloadOnShared;
        message = "${restarts}: it needs idr.mesh.reloadOnShared.";
      }
      {
        assertion = mismatched == [];
        message = "${restarts}: list ca in both idr.mesh.peers.<id>.trust and .shared, or in neither, for ${lib.concatStringsSep ", " mismatched}.";
      }
    ];
    idr.mesh.tls = {
      certificates.envoy = {
        names = ["${config.idr.mesh.id}.mesh"];
        inherit (cfg) spiffe;
      };
      # Envoy follows its certificate's directory by itself.
      onRenew = lib.mkDefault "none";
    };
    # See mesh-bundle.nu.
    systemd.service.serviceConfig = {
      ExecStartPre = lib.mkAfter ["${bundleSteps} start"];
      ExecReload = lib.mkAfter ["${bundleSteps} check" "+${bundleSteps} restart %n"];
    };
  };
}
