_: {
  # Machines with SOPS decrypt the synthetic secrets of the test fixtures.
  defaults = {
    config,
    lib,
    options,
    ...
  }: {
    config = lib.optionalAttrs (options ? sops) {
      sops = {
        age.keyFile = "/etc/test-age-key";
        age.sshKeyPaths = [];
        gnupg.sshKeyPaths = [];
      };
      # This identity is deliberately public.
      environment.etc.test-age-key = {
        source = ./fixtures/runtime-secrets/key.txt;
        mode = "0400";
      };
      system.activationScripts.setupSecrets = lib.mkIf (config.sops.secrets != {} && !config.sops.useSystemdActivation) {deps = ["etc"];};
    };
  };
}
