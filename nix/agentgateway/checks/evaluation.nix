# Checks that need only evaluation: how idr.agentgateway-server becomes
# agentgateway's files. And one that builds: validation while building
# refuses what agentgateway refuses, with dummies for the files that it reads
# on the machine.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    self',
    ...
  }: let
    args = {
      inherit top lib;
      inherit (pkgs.stdenv.hostPlatform) system;
    };
    validation = import ../validation.nix {inherit pkgs lib;};
    command = pkgs.writeText "command" "${lib.getExe self'.packages.agentgateway}\n";
    # A gateway that serves TLS, and a route.
    configuration = changes:
      pkgs.writeText "validate.json" (builtins.toJSON (lib.recursiveUpdate {
          gateways.default = {
            port = 8443;
            protocol = "HTTPS";
            tls = {
              cert = "${validation.dummies}/certificate.pem";
              key = "${validation.dummies}/certificate.pem";
            };
          };
          routes = [
            {
              name = "api";
              backends = [{host = "api.example.test:443";}];
            }
          ];
        }
        changes));
    validate = uncertain: config: lib.removeSuffix "\n" (validation.script {inherit config command uncertain;});
  in {
    checks.agentgateway-evaluation = assert import ./configuration.nix args;
      pkgs.runCommand "agentgateway-evaluation" {} "touch $out";

    checks.agentgateway-build-validation = pkgs.runCommand "agentgateway-build-validation" {} ''
      ${validate false (configuration {})}
      ! ${validate false (configuration {routes = [{backends = 5;}];})} 2> refused.log
      grep --quiet "agentgateway refuses this configuration" refused.log
      ! ${validate false (configuration {gateways.default.prot = "HTTPS";})} 2> typo.log
      grep --quiet "agentgateway refuses this configuration" typo.log
      # A configuration with a file of another kind than its dummy is left to
      # the deployment.
      ${validate true (configuration {gateways.default.tls.cert = "${validation.dummies}/secret";})} 2> deferred.log
      grep --quiet "The deployment validates the rest" deferred.log
      touch $out
    '';
  };
}
