## Grafana Image Renderer

[Grafana](../grafana/README.md) sends a render request to the renderer.
The renderer opens the panel in sandboxed Chromium, calling back to
the Grafana instance that requested it. Keep the renderer private.
[Grafana recommends](https://grafana.com/docs/grafana/latest/setup-grafana/image-rendering/)
at least 4 CPU cores and 16 GiB of memory for rendering.

### Connect a Grafana role

Give the renderer its own [mesh ID](../mesh/README.md) in its role's
[metadata](../../docs/mk-role.md#role-metadata). This example uses the ID of
the [three Grafana replicas](../grafana/README.md#three-replicas)
for the client. Give the renderer and those replicas access to the
[shared SOPS file](../../docs/mk-role.md).

```nix
# nix/role/renderer/flake-module.nix
idr.meta.roles.renderer.rendererId = "9a9a9a9a9a9d";
```

```nix
# In the renderer role on render-1
system.services."renderer-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.grafana-image-renderer];
  idr.mesh.id = meta.rendererId;
  idr.grafana-image-renderer = {
    port = 8081;
    clients.dash = {
      meshId = top.self.idr.meta.roles.grafana.grafanaId;
      psk = {sopsFile = ./renderer.enc.json; key = "psk"; generate.wireguard.psk = true;};
      token = {sopsFile = ./renderer.enc.json; key = "token"; generate.password.length = 64;};
    };
    settings = {
      browser.readiness.timeout = "45s";
      rate-limit.max-limit = 4;
    };
  };
};
```

Use the renderer's [native settings](https://grafana.com/docs/grafana/latest/setup-grafana/image-rendering/flags/)
as nested attributes and `package` to choose a compatible build. Adjust
`rate-limit.max-limit` for the memory available to Chromium. For a limit
below three, lower `rate-limit.min-limit` as well.
With [monitoring](../../docs/monitoring.md), the collector scrapes
`/metrics` and alerts on failures, slow renders and high browser memory use.
For more capacity, enable the same role on another machine.
Set `idr.mesh.rolling.enable = true;` on the renderers for
[rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts).
The default restart check waits for accepted renders to finish. Allow
enough time for them in `idr.mesh.rolling.admissionTimeoutSeconds`.
When replacing a renderer, wait for the new instance to be ready before
retiring the old one. No renderer data needs moving.

Add the client module to the imports of each Grafana replica. It
grants access in both directions and sets Grafana's
`rendering.server_url`, `rendering.callback_url` and `rendering.renderer_token`.
Use a separate token for each Grafana installation. Grafana also uses the
token to sign render sessions.

```nix
# In the grafana service
imports = [
  top.inputs.idr.modules.service.grafana
  top.self.nixosConfigurations.render-1.config.system.services."renderer-${top.self.idr.meta.roles.renderer.id}".idr.grafana-image-renderer.clients.dash.module
  # ... existing database client
];
```

After deployment, open a saved panel's menu in Grafana, choose
[Share link → Generate image](https://grafana.com/docs/grafana/latest/visualizations/dashboards/share-dashboards-panels/#share-an-internal-link-1)
and check that the PNG shows the panel's data.

### In a private namespace

For the [single Grafana instance](../grafana/README.md#single-instance)
in the `charts-<role-id>` namespace, add the renderer there and give both
services the same token. Include Grafana's subpath in `callback_url` if it
serves one.

```nix
# In the Grafana role, with the single instance
idr.secrets."render-${meta.id}" = {sopsFile = ./renderer.enc.json; key = "token"; generate.password.length = 64;};
system.services."renderer-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.grafana-image-renderer];
  idr.network.join = "charts-${meta.id}";
  idr.grafana-image-renderer.settings.server.auth-token = [config.idr.secrets."render-${meta.id}"];
};

# In the grafana service. Here config is the machine's.
idr.grafana.settings.rendering = {
  server_url = "http://127.0.0.1:8081/render";
  callback_url = "http://127.0.0.1:3000/";
  renderer_token = config.idr.secrets."render-${meta.id}";
};
```

### Rotate tokens

The renderer accepts the current and prepared [generated passwords](../../docs/key-rotation.md#generated-secrets)
and keeps the previous one for 48 hours. Deploy the prepared token on
every renderer before the first promotion. After each promotion deploy
all renderers and Grafana instances within 48 hours, in either order.
Both services read the token at startup and restart when it changes.

To rotate a manually supplied token, keep the old and new values in
separate secret references. Use tokens without commas or surrounding
whitespace. The renderer splits tokens on commas.

1. Add the new secret to `settings.server.auth-token` on every renderer.
2. Once all renderers accept both tokens, switch `clients.dash.token` to
   the new secret and keep the old one in `settings.server.auth-token`.
   Outside the mesh, change Grafana's `renderer_token` and leave both
   tokens on the renderer.
3. After every Grafana instance renders with the new token, remove the
   old one from `settings.server.auth-token`.
