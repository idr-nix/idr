# Validation of agentgateway's configuration while it is built, by
# agentgateway itself, with dummies for the files that it reads on the
# machine: a certificate with its key, or a text. A configuration with a
# file of another kind, which agentgateway may refuse for its dummy without
# naming it, is left to the deployment when it is refused: that validates it
# with the machine's files.
{
  pkgs,
  lib,
}: let
  dummies = pkgs.runCommand "idr-agentgateway-dummies" {nativeBuildInputs = [pkgs.openssl];} ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=idr-agentgateway-dummy \
      -addext "subjectAltName=DNS:idr-agentgateway-dummy" -days 36500 -keyout key.pem -out certificate.pem 2>/dev/null
    cat certificate.pem key.pem > $out/certificate.pem
    printf dummy > $out/secret
  '';
in rec {
  inherit dummies;
  # Shell commands that fail unless agentgateway accepts the configuration,
  # as it reads it with the dummies' paths, or the configuration is
  # uncertain: one with a dummy of another kind than its file. The command is
  # a file, one argument a line.
  script = {
    config,
    command,
    uncertain ? false,
  }: ''
    (
      export IDR_AGENTGATEWAY_PROCESS=$TMPDIR HOME=$TMPDIR
      mapfile -t command < ${command}
      if "''${command[@]}" --validate-only -f ${config} > validation.log 2>&1; then
        exit 0
      fi
      cat validation.log >&2
      if ${lib.boolToString uncertain}; then
        echo "The deployment validates the rest with the machine's files." >&2
      else
        echo "agentgateway refuses this configuration" >&2
        exit 1
      fi
    )
  '';
  validated = {
    config,
    command,
    uncertain ? false,
    environment ? {},
  }:
    pkgs.runCommand "idr-agentgateway-validated" {env = environment;} ''
      ${script {inherit config command uncertain;}}
      touch $out
    '';
}
