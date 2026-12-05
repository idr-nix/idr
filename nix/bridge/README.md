## Bridges

With IDR's preset, the machine's own programs have no internet access,
unless `idr.network.physical.rootLink.internet.enable` gives it. A bridge
is a mesh workload that connects these programs to the mesh. Programs connect by the usual
hostname because `/etc/hosts` maps the names in `hosts` to bridge addresses.

Use the gateway's forward proxies for other destinations and `ingress`
for TCP from admitted mesh peers. The bridge forwards TCP without
terminating TLS. Any program in the machine's network namespace can
connect to the bridge's loopback sockets.

```nix
# nix/role/ci/nixos-module.nix
top: {config, lib, ...}: let
  cfg = config.my-project.ci;
  proxyEnv = config.idr.bridges.host.proxies.outbound.forwardProxies.public.environment;
in {
  imports = [top.inputs.idr.modules.nixos.bridge];
  options.my-project.ci.enable = lib.mkEnableOption "the CI machine";

  config = lib.mkIf cfg.enable {
    idr.bridges.host = {
      id = "b4b4b4b4b4b4";
      network = "127.0.2";
      hosts = ["cache.example.com:443" "builder.example.com:443"];
      egress = "outbound";
      ingress."8080" = "127.0.0.1:8080";
    };
    system.services.host = {
      idr.envoy.gateways.outbound = {
        id = "e2e2e2e2e2e2";
        psk = {sopsFile = ./egress-psk.enc.json; key = "psk";};
        egress.forwardProxies.public = {
          allowPublic = true;
          # The machine's programs do not trust the egress's CA.
          tls = false;
          passwords = [{sopsFile = ./proxy-password.enc.json; key = "proxy-password";}];
        };
      };
      # The store, behind the ingress, by its name.
      idr.mesh.peers."e1e1e1e1e1e1" = {
        psk = {sopsFile = ./ci-psk.enc.json; key = "psk";};
        names = ["builder.example.com"];
      };
      # This peer reaches the machine's TCP port 8080 through the bridge.
      idr.mesh.peers."d3d3d3d3d3d3" = {
        psk = {sopsFile = ./port-8080-psk.enc.json; key = "psk";};
        inbound = [{proto = "tcp"; port = 8080;}];
      };
    };
    # For nix-daemon downloads and fixed-output builds that use the proxy variables.
    systemd.services.nix-daemon = {
      wants = [proxyEnv.restartTarget];
      after = [proxyEnv.restartTarget];
      serviceConfig.EnvironmentFile = proxyEnv.path;
    };
    idr.secrets-restarts = [{service = "nix-daemon"; target = proxyEnv.restartTarget;}];
  };
}
```

The egress role imports this machine's
`config.system.services.host.idr.envoy.gateways.outbound.module` and enables
[`idr.forwardProxy`](../envoy/README.md#forward-proxy-for-runtime-destinations).
Use the grant's `url` as a [secret](../secrets/README.md#use-a-secret)
or use its `environment` as in the example. Programs that honor
`no_proxy` bypass the forward proxy for the bridge's hosts. The grant
controls which destinations the forward proxy allows.

Fixed-output builds that request the proxy variables receive the grant's
password. Give the machine's nix-daemon this environment only if its
builds may use the grant.

The grant's `url` and `environment` secrets give the machine's programs the
first password. The egress accepts every listed password. Deploy both
machines together with the new password first and the old one second.
Remove the old password in a later deployment, after the nix-daemon
connections that keep it across the restart end.

A workload of the machine does not see a bridge's names in `/etc/hosts`,
as the [mesh guide](../mesh/README.md#names) describes.
