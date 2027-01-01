## LiveKit SIP resources

Manage [inbound trunks, outbound trunks and dispatch rules](https://docs.livekit.io/reference/telephony/sip-api/)
for a [LiveKit cluster](../livekit/README.md) through its SIP API. The controller
runs as its own service. The [bridges](../livekit-sip/README.md) take calls
while the controller is offline. Applications can manage other objects in
the same cluster.

### Declare a controller

Declare a LiveKit client named `routes` with the mesh ID of the controller,
which its role declares in its [metadata](../../docs/mk-role.md#role-metadata).
This example uses the numbers, domain and gateway credentials of
the [voice role](../livekit-sip/README.md#a-bridge).

```nix
# nix/role/routes/flake-module.nix
idr.meta.roles.routes.routesId = "eeeeeeeeeeee";
```

```nix
# nix/role/routes/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.routes;
  cfg = config.idr.roles.${meta.name};
  media = top.self.nixosConfigurations.media-1.config.system.services."media-${top.self.idr.meta.roles.media.id}";
  sip = top.self.nixosConfigurations.voice-1.config.system.services."voice-${top.self.idr.meta.roles.voice.id}".idr.sip;
  provider = sip.gateways.main.trunks.provider;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "LiveKit SIP provisioning";
  config = lib.mkIf cfg.enable {
    system.services."routes-${meta.id}" = {config, ...}: let
      livekit = config.idr.livekit-client.routes;
    in {
      imports = [
        top.inputs.idr.modules.service.livekit-sip-resources
        media.idr.livekit.clients.routes.module
      ];
      idr.mesh.id = meta.routesId;
      idr.livekit-sip.resources = {
        inherit (livekit) url apiKey apiSecret;
        inboundTrunks.provider = {
          inherit (provider) numbers;
          auth_username = sip.authentication.username;
          auth_password = sip.authentication.password;
        };
        outboundTrunks.provider = {
          inherit (provider) numbers;
          address = provider.domain;
        };
        dispatchRules.incoming = {
          trunks = ["provider"];
          rule.dispatch_rule_individual.room_prefix = "call-";
        };
      };
    };
  };
}
```

Use the fields of LiveKit's `SIPInboundTrunkInfo`, `SIPOutboundTrunkInfo` and
`SIPDispatchRuleInfo`. Each rule's `trunks` lists one or more declared inbound
trunks by local name. IDR fills in their LiveKit IDs. Use
[secret references](../secrets/README.md#secrets-in-module-options) for
passwords and PINs. For another LiveKit installation, supply its HTTP or
HTTPS API URL, API key ID and API secret directly.

### Ownership and changes

Enable the same role on multiple machines for failover. A single replica
holding the current declaration's mesh lease applies the changes and checks
for drift every five minutes by default. Keep the controller's mesh identity
and API URL with the cluster. The controller's
[shared value](../mesh/README.md#shared-values) `livekit-sip-ids` holds the
LiveKit IDs returned on creation under `inboundTrunks`, `outboundTrunks` and
`dispatchRules`, keyed by local name. A peer reading this value can use the
outbound IDs to dial.

Keep local names stable. Set `name` inside a declaration to change its LiveKit
display name in place. A name collision with an application object stops
reconciliation. Give applications and IDR separate inbound numbers and scope
their dispatch rules to their own trunks. A catch-all rule also covers future
trunks.

By default removing a declaration leaves its resource and ownership record
in place. Set `prune = true` to remove previously managed resources omitted
from the declaration, including earlier omissions. Stop assigning the
trunk to new application rules and remove existing references before
pruning it. The controller checks references and deletes a trunk in separate
API requests. To remove all managed objects, deploy the empty declaration
with pruning enabled while the controller is running.

If an application deletes a managed object, the controller reports the
missing ID. Remove the declaration and any rules depending on it, prune,
and then declare the objects again to create replacements with fresh IDs.

If a create request has an uncertain outcome, the controller pauses.
Check the LiveKit inventory and the controller's journal. Once you can
confirm the created ID or that the request failed, [propose a replacement
shared value](../mesh/README.md#shared-values) at its current revision.
Keep every other entry, record the confirmed ID under its local name if
the create succeeded, and set `pending` to `null`. A matching name alone
cannot establish ownership.

### A single controller outside the mesh

Omit `idr.mesh.id` and run one controller in the LiveKit server's private
network namespace. Give it a persistent directory for the ownership record.

```nix
# In the media role, with a LiveKit server in its media namespace
system.services."routes-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.livekit-sip-resources];
  idr.network.join = "media-${meta.id}";
  idr.dataDirs.default = {
    path = "/persist/routes-${meta.id}";
    requiredMount = "/persist";
  };
  idr.livekit-sip.resources = {
    url = "http://127.0.0.1:7880";
    apiKey = "routes";
    apiSecret = {sopsFile = ./media.enc.json; key = "routes";};
    inboundTrunks.provider.numbers = ["+12025550100"];
  };
};
```

Keep `/persist/routes-<role-id>/data/livekit-sip-ids.json` with this controller.
Stop it before moving the directory or resolving an uncertain create in
the file's `value` field.
