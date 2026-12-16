{
  top,
  lib,
  apiID,
  pool,
  registrarID,
  psk,
  leaf,
  endpoint,
}: let
  inherit (top) self;
  db = "cccccccccccc";
  # Two independent signing keys in each public test fixture.
  issuers = sopsFile: let
    ca = name:
      top.idr-lib.certificate {
        inherit name sopsFile;
        ca = true;
      };
  in {
    client = ca "service-accounts";
    serving = ca "service-accounts_next";
  };
  original = issuers ../../../kubernetes-control-plane/checks/fixtures/service-accounts.enc.json;
  replacement = issuers ../../../kubernetes-control-plane/checks/fixtures/service-accounts-forced.enc.json;
  phase = signers: grace: {
    system.services = {
      api.idr.kube-apiserver.nodeAuthorities = lib.mkForce {
        inherit grace;
        client = signers.client.caCert;
        serving = signers.serving.caCert;
      };
      signer.idr.kube-controller-manager.signers = lib.mkForce signers;
    };
  };
  client = port: {
    inherit psk;
    inbound.client = {
      inherit port;
      proto = "tcp";
    };
  };
in
  number: {...}: {
    imports = [self.modules.nixos.kubernetes-control-plane];
    virtualisation.memorySize = lib.mkForce 4096;
    environment.etc = {
      "first-client.crt".source = original.client.caCert;
      "first-serving.crt".source = original.serving.caCert;
      "latest-client.crt".source = replacement.client.caCert;
      "latest-serving.crt".source = replacement.serving.caCert;
    };
    specialisation = lib.mkIf (number == 1) {
      replace.configuration = phase (original // {inherit (replacement) client;}) 45;
      immediate.configuration = phase replacement 0;
    };
    system.services = {
      database = {
        imports = [self.modules.service.etcd];
        idr.dataDirs.default.path = "/var/lib/api-store";
        idr.mesh = {
          id = db;
          peers.${db} = {inherit psk;};
          peers.${apiID} = client 2379;
        };
        idr.etcd = {
          mode = "mesh";
          initialMembers = 2;
          clusterToken = "worker-authorities";
        };
      };
      api = {
        imports = [self.modules.service.kube-apiserver];
        # The driver supplies the non-worker credentials after boot.
        systemd.service.unitConfig.ConditionPathExists = "/var/lib/pki/api.crt";
        systemd.services.authorities.unitConfig.ConditionPathExists = endpoint.caFile;
        idr.mesh = {
          id = apiID;
          peers.${db} = {inherit psk;};
          peers.${pool} = client 6443;
          peers.${registrarID} = client 6443;
        };
        idr.kube-apiserver = {
          bindAddress = "::";
          advertiseAddress = "10.203.0.${toString number}";
          serviceClusterIPRange = "10.96.0.0/16,fd44::/112";
          serving = leaf "api";
          clientCAFile = endpoint.caFile;
          nodeAuthorities = {
            client = original.client.caCert;
            serving = original.serving.caCert;
          };
          serviceAccount = {
            issuers = ["https://api.test"];
            audiences = ["https://api.test"];
            signingKey.path = "/var/lib/pki/sa.key";
            keyFiles = ["/var/lib/pki/sa.pub"];
          };
          etcd.servers = ["http://${db}.mesh:2379"];
          kubelet.client = leaf "caller";
          flags.disable-admission-plugins = "ServiceAccount";
        };
      };
      signer = {
        imports = [self.modules.service.kube-controller-manager];
        idr.network.join = "api";
        systemd.service.unitConfig.ConditionPathExists = "/var/lib/pki/signer.crt";
        idr.kube-controller-manager = {
          api =
            endpoint
            // {
              server = "https://127.0.0.1:6443";
              client = leaf "signer";
            };
          signers = original;
          flags.controllers = "csrsigning";
        };
      };
    };
  }
