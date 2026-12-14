pkgs: let
  deps = pkgs.importNpmLock.buildNodeModules {
    npmRoot = ./.;
    inherit (pkgs) nodejs;
  };
in "env NODE_PATH=${deps}/node_modules ${pkgs.nodejs}/bin/node ${./history.js}"
