# The hosts outside the mesh that the daemon calls and knows from its own
# configuration, reached through the static egress of the gateway that
# `egress` names.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.nix-grpc-store;
  gateway = config.idr.envoy.gateways.${cfg.egress};
  # A provider's keys come from its jwks_url, without discovery at the
  # issuer, where it is set.
  keysUrl = provider: let
    jwks = provider.jwks_url or null;
  in
    if jwks != null
    then jwks
    else provider.issuer or null;
  urls =
    lib.optionals (cfg.oidc != null) (lib.mapAttrsToList (_: keysUrl) cfg.oidc.providers)
    ++ lib.optionals (cfg.niks3 != null) [cfg.niks3.url cfg.niks3.cacheUrl];
  # Names that lead to another mesh peer, as an issuer that an ingress of
  # the mesh serves, stay in the mesh.
  inMesh = top.idr-lib.mesh.inMesh (removeAttrs config.idr.mesh.peers [gateway.id]);
  hosts = lib.filter (host: inMesh host == false) (lib.unique (map top.idr-lib.httpHostPort urls));
in {
  _class = "service";
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.nix-grpc-store.egress = mkOption {
    type = types.nullOr types.nonEmptyStr;
    default = null;
    example = "outbound";
    description = ''
      Name under `idr.envoy.gateways` of the gateway whose egress reaches the
      hosts outside the mesh that nix-grpc-daemon calls. These become the
      gateway's `egress.hosts`, except those that lead to another mesh peer:

      - each OIDC provider's `jwks_url`, or its issuer without `jwks_url`
      - niks3's API and the cache

      List further hosts there, such as the S3 endpoint that niks3 sends
      uploads to, or the host of the `jwks_uri` that an issuer's discovery
      names, where it differs from the issuer's.
    '';
  };

  config = lib.mkIf (config.idr.mesh.enable && cfg.egress != null) {
    assertions = [
      {
        assertion = config.idr.envoy.gateways ? ${cfg.egress};
        message = "idr.nix-grpc-store.egress names ${cfg.egress}, which idr.envoy.gateways lacks.";
      }
    ];
    idr.envoy.gateways.${cfg.egress}.egress.hosts = hosts;
  };
}
