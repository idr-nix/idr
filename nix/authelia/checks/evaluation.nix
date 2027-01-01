# Checks that need only evaluation, and two that build: promtool tests the
# alerts, and Authelia's own binary validates the README's configurations as
# the unit runs them, with synthetic secrets in place of the machine's
# credentials.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.stdenv.hostPlatform) system;
    # A runtime secret reference whose file's name is the secret's.
    secret = name: {
      path = "/run/test-secrets/${name}";
      group = "root";
      reloadTarget = "test-${name}-reload.target";
      restartTarget = "test-${name}-restart.target";
    };
    examples = import ./examples.nix {inherit secret;};
    unitOf = name: example:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules = [
          ({config, ...}: {
            imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
            idr.mesh = {
              enable = true;
              etcd.main = {
                ipv6Prefix = "fd00:1234:5678";
                endpoint = "http://main.etcd.internal:1023";
                username = "mesh";
                password.exec = "printf password";
              };
            };
            # The directory may gain an initial password before the portal
            # updates. Even a fixed-password client needs the patched binary.
            system.services.directory = lib.mkIf (name == "ldap") {
              imports = [top.self.modules.service.ldap];
              idr.mesh.id = "cccccccccccc";
              idr.ldap = {
                domain = "example.test";
                clients.authelia = {
                  meshId = "aaaaaaaaaaaa";
                  psk.exec = "printf synthetic";
                  passwords = [{exec = "printf synthetic";}];
                };
              };
            };
            system.services.auth = {
              imports =
                [top.self.modules.service.authelia example]
                ++ lib.optional (name == "ldap") config.system.services.directory.idr.ldap.clients.authelia.module;
              idr.mesh.id = "aaaaaaaaaaaa";
            };
          })
        ];
      })
      .config;
    authelia = lib.getExe pkgs.authelia;
    # Synthetic values of each kind of secret, made while building.
    generate = pkgs.writers.writeNu "authelia-client-credential" (import ../credential.nix).generate;
    dummies = pkgs.runCommand "authelia-dummy-secrets" {nativeBuildInputs = [pkgs.openssl pkgs.authelia];} ''
      mkdir "$out"
      for name in storage-key oidc-hmac session-secret; do
        printf 'synthetic-%s-0123456789abcdefghijklmnop\n' "$name" > "$out/$name"
      done
      for name in svc-auth--ldap-authelia postgres-password redis-password; do
        printf 'synthetic-%s\n' "$name" > "$out/$name"
      done
      openssl genrsa -out "$out/oidc-jwk" 2048 2> /dev/null
      publicOut="$out/agentgateway-client-digest" out="$TMPDIR/client-secret" ${generate}
      test "$(wc -c < "$TMPDIR/client-secret")" = 72
      # The users file that the machine writes from the examples' users.
      cat > "$out/svc-auth--authelia-users" <<EOF
      users:
        alice:
          displayname: Alice
          email: alice@example.test
          groups: [admins]
          password: "$(${authelia} crypto hash generate argon2 --password synthetic-password | sed -n 's/^Digest: //p')"
      EOF
    '';
    # The unit's command, with its credentials from the dummies.
    validate = name: machine: let
      unit = machine.systemd.services.auth;
      package = machine.system.services.auth.idr.authelia.package;
      file = machine.system.services.auth.configData."authelia.yml".source;
    in
      assert lib.assertMsg (name != "ldap" || package.outPath == (pkgs.callPackage ../package.nix {}).outPath) "IDR LDAP must enforce restricted binds even before enabling initial passwords."; ''
        credentials=$PWD/${name}
        mkdir "$credentials"
        ${lib.concatMapStrings (entry: let
            parts = lib.splitString ":" entry;
          in ''
            cp ${dummies}/${baseNameOf (lib.last parts)} "$credentials/${lib.head parts}"
          '')
          unit.serviceConfig.LoadCredential}
        sed "s#/run/credentials/auth.service#$credentials#g" ${file} > ${name}.yml
        (
          ${lib.concatStrings (lib.mapAttrsToList (variable: value: ''
          export ${variable}=${lib.replaceStrings ["/run/credentials/auth.service"] ["$credentials"] value}
        '') (lib.filterAttrs (variable: _: lib.hasPrefix "AUTHELIA_" variable || lib.hasPrefix "X_AUTHELIA_" variable) unit.environment))}
          ${lib.getExe package} config validate --config ${name}.yml
        ) > ${name}.log 2>&1 || { cat ${name}.log; exit 1; }
        # Authelia's output names no secret.
        if grep --fixed-strings --quiet synthetic- ${name}.log; then cat ${name}.log; exit 1; fi
      '';
    refusing = lib.recursiveUpdate examples.file {
      idr.authelia.settings.access_control.rules = lib.mkForce [
        {
          domain = ["app.example.test"];
          policy = "sometimes";
        }
      ];
    };
  in {
    checks.authelia-evaluation = pkgs.runCommand "authelia-evaluation" {alerts = import ./configuration.nix {inherit top lib system;};} ''
      ${lib.concatStrings (lib.mapAttrsToList (name: example: validate name (unitOf name example)) examples)}
      # And refuses a mistake.
      ! (${validate "refusing" (unitOf "refusing" refusing)}) > /dev/null
      grep --quiet "sometimes" refusing.log
      touch "$out"
    '';
  };
}
