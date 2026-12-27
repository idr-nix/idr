# Exercise the same commands that are pinned beside a workload's executable.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    host = "127.0.0.1";
    settings = import ../readiness/settings.nix {inherit lib pkgs;};
    fixture = port: let
      evaluated = lib.evalModules {
        modules = [
          {
            options.checks = import ../readiness/options.nix lib;
            config.checks = {
              api.http = {
                inherit host port;
                path = "/ready";
              };
              redirect.http = {
                inherit host port;
                path = "/redirect";
              };
              accepted.http = {
                inherit host port;
                path = "/accepted";
                status = 202;
              };
              socket.tcp = {inherit host port;};
              name.dns = {
                inherit host port;
                name = "voice.example.";
              };
              missing.dns = {
                inherit host port;
                name = "absent.example.";
              };
              rpc.grpc = {
                inherit host;
                port = port + 1;
                service = "voice";
              };
              # Answers after more than a second.
              slow = {
                timeoutSeconds = 4;
                grpc = {
                  inherit host;
                  port = port + 1;
                  service = "slow";
                };
              };
            };
          }
        ];
      };
    in {
      inherit port;
      checks = settings evaluated.config.checks;
    };
    # Also usable with the Nix sandbox disabled and another check running.
    fixtures = pkgs.writeText "readiness-test-ports.json" (builtins.toJSON (map fixture [35861 39821 42371]));
    python = pkgs.python3.withPackages (ps: [ps.dnspython ps.grpcio-health-checking]);
  in {
    checks.mesh-readiness-protocols = pkgs.runCommand "idr-mesh-readiness-protocols" {} ''
      ${lib.getExe python} ${./readiness-protocols.py} ${fixtures}
      touch "$out"
    '';
  };
}
