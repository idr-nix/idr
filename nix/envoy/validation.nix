# Validation of Envoy's configuration while it is built, by idr-envoy-validate, with
# dummies for the files that Envoy reads on the machine.
{
  pkgs,
  lib,
}: let
  dummies = pkgs.runCommand "idr-envoy-dummies" {nativeBuildInputs = [pkgs.openssl];} ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=idr-envoy-dummy \
      -days 36500 -keyout key.pem -out certificate.pem 2>/dev/null
    cat certificate.pem key.pem > $out/certificate.pem
    head --bytes 80 /dev/zero > $out/ticket-key
    printf dummy > $out/secret
  '';
  validate = lib.getExe' (pkgs.callPackage ./supervisor {}) "idr-envoy-validate";
in {
  inherit dummies validate;
  # The files are validate.json and the command, as in the configuration's
  # directory.
  validated = {
    config,
    command,
  }:
    pkgs.runCommand "idr-envoy-validated" {} ''
      ${validate} ${config} ${command} ${dummies} $out
    '';
}
