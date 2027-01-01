## Element Web

Serve Element Web and its bundled Element Call widget with
[Nginx](../nginx/README.md). Give the client its
[own HTTPS origin](https://github.com/element-hq/element-web/blob/develop/apps/web/README.md#important-security-notes).
For example, Alice opens `chat.example.org` and signs in as
`@alice:example.org`. Her browser discovers `https://matrix.example.org`
from `https://example.org/.well-known/matrix/client`. It connects directly
to that homeserver.

### Serve the client

This role publishes the client through an existing [Envoy ingress](../envoy/README.md#gateways).
It declares the client's mesh ID in its [metadata](../../docs/mk-role.md#role-metadata).
The gateway needs an HTTPS listener and a certificate for `chat.example.org`.

```nix
# nix/role/chat/flake-module.nix
idr.meta.roles.chat.chatId = "c0c0c0c0c0c0";
```

```nix
# nix/role/chat/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."chat-${meta.id}" = {config, ...}: let
  host = "chat.example.org";
  port = 8080;
  ingress = top.self.idr.meta.roles.ingress;
  cluster = "element-${meta.chatId}";
in {
  imports = [
    top.inputs.idr.modules.service.element-web
    top.inputs.idr.modules.service.envoy-gateways
  ];
  idr.mesh.id = meta.chatId;
  idr.mesh.peers.${ingress.ingressId}.inbound.http = {proto = "tcp"; inherit port;};
  idr.mesh.healthChecks.ready.http = {inherit port; host = "::1"; path = "/version";};
  idr.element-web.settings = {
    default_server_name = "example.org";
    disable_custom_urls = true;
    web_base_url = "https://${host}/";
  };
  idr.nginx.settings.http.server.element = {
    listen = "[::]:${toString port}";
    server_name = host;
    gzip = true;
    gzip_vary = true;
    gzip_types = "application/javascript application/json application/wasm text/css image/svg+xml";
  };
  idr.envoy.gateways.edge = {
    id = ingress.ingressId;
    psk = {sopsFile = ./edge-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    ingress.envoy = {
      meshClusters.${cluster} = {peer = meta.chatId; inherit port;};
      resources.routes = [{
        name = config.idr.envoy.gateways.edge.ingress.routes;
        virtual_hosts = [{
          name = cluster;
          domains = [host "${host}:443"];
          routes = [{match.prefix = "/"; route = {inherit cluster;};}];
        }];
      }];
    };
  };
};
```

On the gateway, import `chat.idr.envoy.gateways.edge.module`, taking `chat`
from `top.self.nixosConfigurations.chat-1.config.system.services."chat-${top.self.idr.meta.roles.chat.id}"`.
For a local installation, the Element Web import, `idr.element-web.settings`
and an explicit Nginx listener are enough.

Use [Element Web settings](https://github.com/element-hq/element-web/blob/develop/docs/config.md)
as Nix attributes. Everyone who can load the site can read both configuration
files. Keep credentials on the homeserver. With [delegated login](../continuwuity/README.md#accounts),
Element discovers the Matrix OAuth issuer and can register itself as a
client. The homeserver holds the secret for the identity provider.
IDR disables the public integration manager by default. To use one, set
both `integrations_ui_url` and `integrations_rest_url`.

To specify the homeserver directly, replace `default_server_name` with the
following setting. The URL must work from the user's browser.

```nix
# In the chat service
idr.element-web.settings.default_server_config."m.homeserver".base_url =
  "https://matrix.example.org";
```

### Calls

For [Continuwuity with LiveKit](../continuwuity/README.md#calls), use
Element Call for all calls and enable sticky call memberships on the
bundled widget. The widget obtains a room token through the homeserver.
The browser needs to reach LiveKit and the advertised media or TURN
endpoints.

```nix
# In the chat service
idr.element-web = {
  settings.element_call.use_exclusively = true;
  callSettings.matrix_rtc_mode = "matrix_2_0";
};
```

`settings` serves `/config.json` and `callSettings` serves
`/widgets/element-call/config.json`. Choose the
[call mode](https://github.com/element-hq/element-call/blob/main/docs/matrix_rtc_modes.md)
for the homeserver. Leave the widget's choice open when users can sign
in to homeservers with different capabilities.

If an ordinary member cannot start or join a call in an existing room,
check its power levels. Element Web checks permission to send
`org.matrix.msc3401.call.member` even in sticky mode. For members at
level 0, set that entry under `events` in the room's `m.room.power_levels`
to 0, preserving the other entries. Element Web sets it when creating
a room.

### Replicas and updates

Enable the same role on more machines with the same mesh ID and settings.
The replicas serve static files. Keep the public origin stable so returning
browsers can use their existing sessions. Change the package or settings
and deploy the replicas together. Nginx reloads, and users pick up new
settings on a page refresh. During a rolling update, an open tab can
request an asset from a different release. Refresh the tab after all
replicas switch. To retire a replica, drain it and remove the role.

To serve the release elsewhere, use
`top.inputs.idr.packages.${system}.element-web` as the document root and
provide the configuration files at the paths above. Set
`integrations_ui_url` and `integrations_rest_url` to `null` in the site's
`config.json` to keep the public integration manager disabled. To switch
releases in the module, set `idr.element-web.package` to another release
with the same layout.
