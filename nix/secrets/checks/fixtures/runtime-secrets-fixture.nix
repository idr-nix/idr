{
  top,
  useVM,
}: {lib, ...}: {
  imports = with top.self.modules.nixosTest; [disk-storage sops-key];

  globalTimeout = 15 * 60;

  defaults = {
    imports = with top.self.modules.nixos; [sops secrets systemd];
    _module.args.inputs = top.inputs;

    idr.secrets.api-token = {
      sopsFile = ../../../testing/fixtures/runtime-secrets/initial.enc.json;
      format = "json";
      key = "api_token";
    };

    users.users.my-app = {
      isSystemUser = true;
      group = "my-app";
    };
    users.groups.my-app = {};
    users.users.untrusted = {
      isNormalUser = true;
      group = "untrusted";
    };
    users.groups.untrusted = {};
  };

  containers = lib.optionalAttrs (!useVM) {machine = {};};
  nodes = lib.optionalAttrs useVM {
    machine = {
      virtualisation = {
        memorySize = 2048;
        cores = 2;
      };
      networking.useDHCP = false;
    };
  };
}
