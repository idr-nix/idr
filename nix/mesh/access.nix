# Keep the signed payload byte-for-byte. In particular, serializing an
# equivalent Nix attrset need not reproduce the operator's JSON.
_: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.idr.mesh;
  declarations = lib.concatMap (c: lib.optional (c.authorization != null) c.access.signed) (lib.attrValues cfg.etcd);
  resolve = {
    authority,
    grant,
  }: let
    inherit (authority) file key;
    inherit (grant) machine;
    document = lib.importJSON file;
    published = document."${key}_access_unencrypted" or {};
    envelope = published.declarations.${machine} or (throw "No signed mesh declaration for ${grant.user}. Enter the owning project's development shell with signing access.");
    payload = builtins.fromJSON envelope.payload;
    signer = document."${key}_pub_unencrypted";
  in
    assert lib.assertMsg ((published.version or null)
      == 1
      && (envelope.version or null) == 1
      && (payload.version or null) == 1
      && lib.isInt payload.generation
      && payload.generation > 0
      && payload.grant == grant)
    "The signed mesh declaration of ${grant.user} differs from its configuration. Refresh it in the signing project before deploying.";
    assert lib.assertMsg (builtins.match "ssh-ed25519 [A-Za-z0-9+/=]+( [^\n\r]*)?" signer != null)
    "Expected a single Ed25519 public key for ${grant.user}."; {
      entry = {
        inherit (grant) ipv6Prefix machine;
        inherit envelope;
      };
      verify = let
        allowed = pkgs.writeText "allowed-signers" "idr ${signer}\n";
        signature = pkgs.writeText "mesh-access.sig" envelope.signature;
        message = pkgs.writeText "mesh-access-payload" envelope.payload;
      in ''
        ${lib.getExe' pkgs.openssh "ssh-keygen"} -Y verify -n idr-mesh-access-v1 -I idr -f ${allowed} -s ${signature} < ${message}
      '';
    };
  resolved = map resolve declarations;
  manifest = pkgs.writers.writeJSON "mesh-access.json" {
    version = 1;
    declarations = map (r: r.entry) resolved;
  };
in {
  config = lib.mkIf (cfg.enable && declarations != []) {
    environment.etc."idr-mesh/access.json".source = pkgs.runCommand "idr-mesh-access.json" {} ''
      ${lib.concatMapStrings (r: r.verify) resolved}
      cp ${manifest} "$out"
    '';
  };
}
