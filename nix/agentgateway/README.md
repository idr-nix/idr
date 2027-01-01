## agentgateway

Run [agentgateway](https://agentgateway.dev) as a gateway for LLM providers,
MCP servers and agents on the [IDR service mesh](../mesh/README.md) or in a
[private namespace](../network/README.md).

For HTTP inspection on selected client workloads and incoming routes, see
[Coraza HTTP inspection](../coraza/README.md).

Import `modules.service.agentgateway-server` into a modular service. Set
`gateways`, `routes`, `backends`, `policies`, `llm`, `mcp` and `config`
directly under `idr.agentgateway-server`. Use agentgateway's own format, as
described in its [configuration overview](https://agentgateway.dev/docs/standalone/latest/configuration/overview/)
and [schema reference](https://agentgateway.dev/docs/standalone/latest/reference/configuration/).

### Example gateway for an application

The `llm-gateway` role runs a service named `gateway`. It accepts requests
for `gpt-5.5` from the application `chat` and uses its provider key to
forward them to OpenAI. Give the gateway a [route](../network/README.md#route-traffic)
to the provider on TCP port 443. The roles declare their services' mesh IDs
in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/llm-gateway/flake-module.nix
idr.meta.roles.llm-gateway.gatewayId = "cccccccccccc";

# nix/role/chat/flake-module.nix
idr.meta.roles.chat.chatId = "aaaaaaaaaaaa";
```

```nix
# nix/role/llm-gateway/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.llm-gateway;
  cfg = config.idr.roles.${meta.name};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the LLM gateway role";

  config = lib.mkIf cfg.enable {
    system.services."gateway-${meta.id}" = {config, ...}: {
      imports = [top.inputs.idr.modules.service.agentgateway-server];
      idr.secrets = {
        app-psk = {sopsFile = ./app-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        provider-key = {sopsFile = ./provider.enc.json; key = "key";};
      };
      idr.mesh = {
        id = meta.gatewayId;
        peers.${top.self.idr.meta.roles.chat.chatId} = {
          psk = config.idr.secrets.app-psk;
          inbound.llm = {proto = "tcp"; port = 80;};
        };
      };
      idr.network = {
        dns.upstream = "physical";
        links.physical.routes = top.idr-lib.uplinkRoutes {https = {proto = "tcp"; port = 443;};};
      };
      idr.agentgateway-server = {
        gateways.llm.port = 80;
        llm = {
          gateways = ["llm"];
          models = [{
            id = "chat";
            name = "gpt-5.5";
            provider = "openAI";
            params.apiKey.file = config.idr.secrets.provider-key;
            authorization.rules = [
              ''cidr("${top.idr-lib.meshRange {inherit (config.idr.mesh) ipv6Prefix; id = top.self.idr.meta.roles.chat.chatId;}}").containsIP(source.address)''
            ];
          }];
        };
      };
    };
  };
}
```

On the machine, set
`idr.roles.${top.self.idr.meta.roles.llm-gateway.name}.enable = true`.
See [idr-mk-role](../../docs/mk-role.md).

The model's rule checks the application's source address against its mesh
range: the mesh's `ipv6Prefix`, the application's twelve-digit mesh ID in
three groups of four, then `::/96`. Inside the application's service,
`top.inputs.idr.lib.meshRange config.idr.mesh` gives this range as the text
`"<prefix>:<aaaa>:<bbbb>:<cccc>::/96"`.

The peer's `inbound` lists the gateway ports that the application may
connect to, as the mesh's [firewall](../mesh/README.md#firewall) requires.

In the application service, declare the gateway as the peer
`idr.mesh.peers.${top.self.idr.meta.roles.llm-gateway.gatewayId}`.
Set its `psk` to a reference to the same pre-shared key and its `names`
to `["api.openai.com"]`. The application resolves that name to the gateway and
calls `http://api.openai.com/v1/chat/completions` without a key.

To add an MCP server, here the `tools` service, peer it with the gateway
using the same pre-shared key on both sides. The gateway connects to the
MCP server, so the MCP server's service lists the port in its own entry for
the gateway. The gateway's entry for the MCP server needs no `inbound`.

```nix
# nix/role/tools/flake-module.nix
idr.meta.roles.tools.toolsId = "bbbbbbbbbbbb";

# nix/role/tools/nixos-module.nix, in the tools service
idr.mesh.peers.${top.self.idr.meta.roles.llm-gateway.gatewayId} = {
  # ... pre-shared key
  inbound.http = {proto = "tcp"; port = 8000;};
};
```

Add these settings to the `gateway` service in the `llm-gateway` role. They
also open the new gateway's port to the application.

```nix
# In the gateway service. Here roles is top.self.idr.meta.roles.
idr.mesh.peers.${roles.tools.toolsId}.psk = {sopsFile = ./tools-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
idr.agentgateway-server = {
  gateways.mcp.port = 8080;
  mcp = {
    gateways = ["mcp"];
    targets = [{
      name = "tools";
      mcp.host = "http://${roles.tools.toolsId}.mesh:8000/mcp";
    }];
  };
};

# In the gateway service, in its peer for chat
inbound.mcp = {proto = "tcp"; port = 8080;};
```

### Applications

An application can add its own models or MCP targets to a gateway. Import
`modules.service.agentgateway` into the application's service and set
`idr.agentgateway`. The application's role selects the gateway, and the
gateway's role imports the application's module.

| Option | Set by | Purpose |
|---|---|---|
| `idr.agentgateway.id` | role | The gateway's mesh ID. Without it the service uses no gateway. |
| `idr.agentgateway.psk` | role | Secret source for the pre-shared key between the application and the gateway. Both machines read the source. |
| `idr.agentgateway.names` | application | Domains that the application resolves to the gateway. |
| `idr.agentgateway.tls` | application | Of `names`, those that the application calls over HTTPS. The gateway has a certificate for them, and the application trusts it. |
| `idr.agentgateway.recipientMachines` | role | Machines of other projects that read SOPS files for sources in the gateway configuration. The PSK source lists its own recipients in `recipientMachines`. |
| Every other field under `idr.agentgateway` | application | Configuration to merge into the gateway's `idr.agentgateway-server`, in the same format. Typically a model in `llm.models` or a target in `mcp.targets`. |
| `idr.agentgateway.module` | idr | The gateway's service imports this module from the application's configuration. It makes the application a mesh peer of the gateway, opens the gateway's serving ports to it and adds its configuration and secrets to the gateway. |

The module opens, over TCP, the port of each gateway that `llm.gateways`,
`mcp.gateways`, `routes` and `tcpRoutes` name. A `<gateway>/<listener>`
reference opens its gateway's port: listeners share their gateway's port.
Without `gateways`:

- LLM and MCP use their deprecated `port` if it is set. Otherwise they attach
  to the gateway named `default` when it serves HTTP, LLM only without
  `llm.tls`. Otherwise LLM serves on port 4000 and MCP on port 3000, and the
  module opens that port.
- Routes attach to `default` when it serves HTTP, and TCP routes when it
  serves TCP.

A gateway that only `ui.gateways` names stays closed to the application.
Because listeners share their gateway's port, keep the UI on a gateway of its
own.

The `chat` service declares a model and restricts it to requests from its
own mesh range.

```nix
# nix/chat/flake-module.nix
top: {
  flake.modules.service.chat = {config, ...}: {
    imports = [top.inputs.idr.modules.service.agentgateway];
    # ... application process
    idr.agentgateway = {
      names = ["api.openai.com"];
      llm.models = [{
        id = "${config.idr.mesh.id}-chat";
        name = "gpt-5.5";
        provider = "openAI";
        authorization.rules = [''cidr("${top.inputs.idr.lib.meshRange config.idr.mesh}").containsIP(source.address)''];
      }];
    };
  };
}
```

In the deployment project, the application's role sets the mesh IDs and
supplies the keys. Use a secret source wherever the gateway's own
configuration takes a secret reference. Use the fields of `idr.secrets`
here, omitting `recipientMachines`. For a SOPS source, give `sopsFile`
(the file path) with `key`. A source takes `asPath = true` as well, with the
same effect as on a [reference](#secrets). For a generated secret, give `exec` or
`template` with its inputs in `secrets`. The inputs may be empty, as in
`{exec = "printf example"; secrets = {};}`. For the
[previous value](../secrets/README.md#keep-the-previous-value-during-rotation),
give `previousOf` the source of the current value.
The gateway's machine reads these secrets. The application's process never
receives them. IDR refuses references such as `config.idr.secrets.<name>`
here, including in the inputs (`secrets`) of a generated source, because
they are paths on the application's machine.

A gateway in the same project automatically becomes a recipient of a SOPS
file it reads only when the file is in one of the project's machine or role
directories, like `./provider.enc.json` in the role below. For a gateway in
another project, list its machine in `idr.agentgateway.recipientMachines`
for configuration sources and in the PSK source's `recipientMachines` for
the PSK. Files elsewhere follow their own recipient rules. That project has
the application as its input, so the application cannot read its metadata:
declare the gateway's mesh ID in the application's role, and read it from
there in the gateway's role.

```nix
# nix/role/chat/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.chat;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."chat-${meta.id}" = {
      imports = [top.inputs.chat.modules.service.chat];
      idr.mesh.id = meta.chatId;
      idr.agentgateway = {
        id = top.self.idr.meta.roles.llm-gateway.gatewayId;
        psk = {sopsFile = ./gateway-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        llm.models = [{
          id = "${meta.chatId}-chat";
          params.apiKey.file = {sopsFile = ./provider.enc.json; key = "key";};
        }];
      };
    };
  };
}
```

When both services run on the same machine, bind
`chat = config.system.services."chat-${top.self.idr.meta.roles.chat.id}";`
in the `let` of the gateway's role and add `chat.idr.agentgateway.module` to
the `imports` of the gateway's service. For `chat` on another machine in the
same project, such as `chat-1`, use
`top.self.nixosConfigurations.chat-1.config.system.services."chat-${top.self.idr.meta.roles.chat.id}".idr.agentgateway.module`
in the gateway service's `imports` list. The application must select the
gateway's mesh ID in the same mesh. Importing a module from an application
that selects a different gateway or belongs to another mesh fails evaluation.

The gateway's [merging rules](#merging) apply. For example, if an
application declares a model with `id = "chat"`, the gateway's role can set
`authorization` or the provider key on the model with the same `id` in
`idr.agentgateway-server.llm.models`.

#### HTTPS to the gateway

An application reaches the gateway over plain HTTP unless it lists a name in
`idr.agentgateway.tls`. For those names the mesh issues the gateway the
[certificate](../mesh/README.md#certificates) `agentgateway`, from the
gateway's own authority, and renews it daily without a new process. The
application's trust bundle gets that authority.

```nix
# nix/chat/flake-module.nix, in flake.modules.service.chat
idr.agentgateway = {
  names = ["api.openai.com"];
  tls = ["api.openai.com"];
  # ...
};
```

The gateway's role sets the passphrase of the authority, and a gateway that
serves the certificate. The certificate exists only while an application
lists a name in `tls`, so the role adds that gateway only then.

```nix
# nix/role/llm-gateway/nixos-module.nix, in the gateway service
idr.secrets.gateway-ca = {sopsFile = ./gateway-ca.enc.json; key = "passphrase"; generate.password = {};};
idr.mesh.tls.caSecret = config.idr.secrets.gateway-ca;
idr.agentgateway-server = {
  gateways.secure = lib.mkIf (config.idr.mesh.tls.certificates ? agentgateway) {
    port = 443;
    protocol = "HTTPS";
    tls = {inherit (config.idr.mesh.tls.certificates.agentgateway) cert key;};
  };
  # In place of the list above.
  llm.gateways = ["llm"] ++ lib.optional (config.idr.mesh.tls.certificates ? agentgateway) "secure";
};
```

The application then calls `https://api.openai.com/v1/chat/completions`, as
it would call the provider. The deployment that first sets
`idr.mesh.tls.caSecret` restarts the gateway.

### Configuration

IDR provides five options under `idr.agentgateway-server`.

| Option | Default | Use |
|---|---|---|
| `package` | IDR's build of the release's source | Choose the agentgateway package to run. Where no binary cache has the default, its build takes about 40 minutes. |
| `args` | `[]` | Pass additional command line arguments to agentgateway. |
| `drainOnStop` | `30` | Give a stopping or replaced process this many seconds to end its connections. This sets the default for `config.connectionTerminationDeadline`. Of these five options, only a change to this one [restarts the service](#deployments). |
| `oidcCookieSecret` | `null` | Secret reference to the key that protects the session cookies of `oidc` policies: 64 hexadecimal characters, as `openssl rand -hex 32` prints. agentgateway needs it for any `oidc` policy, on the [UI](#ui) or on a route, and refuses the configuration without it. A changed key starts a new process. |
| `threadPerCore` | `true` | Run a thread with its own listeners on each core. Only this mode lets a new process start beside the serving one. |

Set `config.statsAddr` to an address with a port, or to `"off"` to disable
[Prometheus metrics](#monitoring). The default is `"[::]:15020"`.

For SQLite, set `config.database.url` to a database file under the gateway's
state directory, `/var/lib/idr-agentgateway-gateway-<role-id>` for the
`gateway` service above. Set `idr.dataDirs.default.path` to a
dedicated directory on persistent storage. On the host, the database file
is under `<idr.dataDirs.default.path>/data`.
[Service data directories](../systemd/README.md#data-directories-of-modular-services)

IDR sets `config.adminAddr` and `config.readinessAddr` to Unix sockets.
Set a field to `null` to omit it and unset its default. Setting
`config.statsAddr = null` turns off Prometheus metrics, just as `"off"` does.
IDR treats every `$` literally, so `$VAR` stays as written and a regular
expression such as `^/v1/.*$` keeps its end anchor.

### UI

The UI is off unless the role adds a `ui` section. Give the UI a gateway of
its own, so that only peers whose entry on the gateway lists its port in
`inbound` reach it. Give it a password too: everyone who connects through
those peers or an ingress sees the UI.

```nix
# nix/role/desktop/flake-module.nix
idr.meta.roles.desktop.desktopId = "dddddddddddd";

# nix/role/llm-gateway/nixos-module.nix, in the gateway service
# A peer whose users open the UI.
idr.mesh.peers.${top.self.idr.meta.roles.desktop.desktopId} = {
  # ... pre-shared key
  inbound.ui = {proto = "tcp"; port = 8081;};
};
idr.agentgateway-server = {
  htpasswd.ui.users.admin = {sopsFile = ./ui.enc.json; key = "admin";};
  gateways.ui.port = 8081;
  ui = {
    gateways = ["ui"];
    policies.basicAuth = {
      mode = "strict";
      htpasswd.file = config.idr.agentgateway-server.htpasswd.ui.file;
    };
  };
};
```

Each user's secret is its password hash, what `htpasswd -nB <user>` prints
after the colon, and the machine writes the file. The `desktop` service
then opens `http://<id>.mesh:8081/ui/`, with the gateway's ID. To open
the UI in a browser outside the mesh, serve this gateway through an ingress,
as in [Access from outside the mesh](#access-from-outside-the-mesh). The
password applies there too.

The UI can use `oidc` instead of `basicAuth`. Set `oidcCookieSecret` for it.
Keep the generated cookie key stable across replicas. Replacing it ends
existing sessions. Get the client secret from the identity provider.

```nix
# nix/role/llm-gateway/nixos-module.nix, in the gateway service
idr.secrets = {
  oidc-cookie = {
    sopsFile = ./ui.enc.json;
    key = "cookie";
    generate.random = {bytes = 32; encoding = "hex";};
    rotate = null;
  };
  oidc-client = {sopsFile = ./ui.enc.json; key = "client";};
};
idr.agentgateway-server = {
  oidcCookieSecret = config.idr.secrets.oidc-cookie;
  gateways.ui.port = 8081;
  ui = {
    gateways = ["ui"];
    policies.oidc = {
      issuer = "https://id.example.com/realms/ops";
      clientId = "agentgateway";
      clientSecret = config.idr.secrets.oidc-client;
      redirectURI = "https://gateway.example.com/oauth/callback";
    };
  };
};
```

agentgateway fetches the issuer's discovery document unless
`authorizationEndpoint`, `tokenEndpoint` and `jwks` are given. Without them,
give the gateway a [route to the issuer](../network/README.md#route-traffic).

`config.storage.mode` defaults to `"readOnly"`: the UI shows the
configuration and cannot change it. It shows all of it to its users,
including the secrets that the configuration holds as [text](#secrets).

### Access from outside the mesh

To publish an agentgateway listener on a public domain, import
`modules.service.envoy-gateways` and declare a named gateway with an
`ingress` block. The example calls it `public`. Envoy presents the domain's
certificate and forwards requests to agentgateway over the mesh. Grant that
peer access to the listener port in `inbound`. [Envoy gateways](../envoy/README.md#gateways)

These requests all come from the ingress's mesh range, so a rule by source
address cannot tell their callers apart. Give such a gateway authentication
of its own, such as an API key for each caller, and let a model's rule admit
the ingress's range.

```nix
# nix/role/llm-gateway/nixos-module.nix, in the gateway service
imports = [
  top.inputs.idr.modules.service.agentgateway-server
  top.inputs.idr.modules.service.envoy-gateways
];
idr.secrets.partner-key = {sopsFile = ./partner.enc.json; key = "key";};
# Allow the ingress to connect to the public gateway's port.
idr.mesh.peers.${config.idr.envoy.gateways.public.id}.inbound.http = {proto = "tcp"; port = 8082;};
idr.agentgateway-server = {
  gateways.public = {
    port = 8082;
    apiKey = {
      mode = "strict";
      keys = [{
        key = config.idr.secrets.partner-key;
        allowedModels = ["gpt-5.5"];
      }];
    };
  };
  llm.gateways = ["llm" "public"];
};
idr.envoy.gateways.public = let
  name = "${config.idr.mesh.id}-llm";
in {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  ingress.certificates = [top.config.idr.secrets."tls-${meta.id}".certificate];
  ingress.envoy.resources = {
    routes = [{
      name = config.idr.envoy.gateways.public.ingress.routes;
      virtual_hosts = [{
        inherit name;
        domains = ["llm.example.com"];
        # Without Envoy's limit of 15 seconds for a response.
        routes = [{match.prefix = "/"; route = {cluster = name; timeout = "0s";};}];
      }];
    }];
    clusters = [{
      inherit name;
      type = "STRICT_DNS";
      dns_lookup_family = "V6_ONLY";
      load_assignment = {
        cluster_name = name;
        endpoints = [{
          lb_endpoints = [{
            endpoint.address.socket_address = {
              address = "${config.idr.mesh.id}.mesh";
              port_value = 8082;
            };
          }];
        }];
      };
    }];
  };
};
```

The ingress's role imports
`config.system.services."gateway-${top.self.idr.meta.roles.llm-gateway.id}".idr.envoy.gateways.public.module`,
as for any [application of an ingress](../envoy/README.md#example-an-ingress-for-a-public-status-page).
A caller then sends `Authorization: Bearer <key>` to
`https://llm.example.com/v1/chat/completions`.

### Several instances

The gateway's service can run on several machines with the same mesh ID, as
the replicas of any [mesh](../mesh/README.md) service. Give each machine's
service the same role configuration and the same applications' modules
(`idr.agentgateway.module`), so that every instance serves the same
configuration. An application resolves its `names` to the instances and
reaches any of them. An instance that stops leaves the others serving.

With `tls`, each instance has its own certificate from the gateway's shared
authority. Set `idr.mesh.tls.caSecret` to the same passphrase on each machine.

A deployment applies to each machine's instance on its own. The machines may
deploy at the same time.

### Outside the mesh

For a local application, put the gateway and its callers in the same private
namespace. Omit `idr.mesh.id` or set `idr.mesh.enable = false` to keep the ID.
Configure the gateway directly. Application modules that grant access by
mesh identity require the mesh.

```nix
# In the chat role, in place of its service above
idr.network.namespaces."tools-${meta.id}" = {};
system.services = {
  "gateway-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.agentgateway-server];
    idr.network.join = "tools-${meta.id}";
    idr.agentgateway-server = {
      gateways.mcp.port = 8080;
      mcp = {
        gateways = ["mcp"];
        targets = [{name = "tools"; mcp.host = "http://127.0.0.1:8000/mcp";}];
      };
    };
  };
  "tools-${meta.id}" = {
    # ... process
    idr.network.join = "tools-${meta.id}";
  };
  "chat-${meta.id}" = {
    # ... process
    idr.network.join = "tools-${meta.id}";
  };
};
```

The `chat` service calls `http://127.0.0.1:8080/mcp`. Services that share
the namespace can also reach the tools server directly on port 8000.

### Merging

- `gateways` merges as a Nix attribute set.
- Entries with the same `name` merge in `routes`, `tcpRoutes`, `backends`,
  `routeGroups`, `llm.providers`, `llm.virtualModels` and `mcp.targets`.
  This also applies to a gateway's `listeners` and a route group's `routes`.
- In top-level `policies`, set both `name.namespace` and `name.name` on each
  entry. Entries merge when both fields match. An entry missing either field
  stays in place as written.
- In `llm.models`, entries with the same `id` merge. One module can declare
  the model with `id = "chat"` and another can supply its API key. Requests
  use the model's `name`, which several models may share.
- Other lists concatenate.

### Secrets

Declare sources in the service's `idr.secrets`. To use a secret in
the agentgateway configuration, pass its reference, `config.idr.secrets.<name>`.

- Where agentgateway reads a file, the reference supplies the file's path.
  These are the `file` fields, such as `params.apiKey.file`,
  `backendAuth.key.value.file` or `basicAuth.htpasswd.file`, the `cert`,
  `key` and `root` of `tls` and `backendTLS`, and `config.caAuthToken` and
  `config.xdsAuthToken`. A field named `file` gets a path wherever it is,
  even as a header's name in a header map.
- Everywhere else the reference supplies the secret's text, as in
  `config.session.key`, `config.database.url`, the `key` of an `apiKey`
  policy or the `secretAccessKey` of `backendAuth.aws`. A program that
  agentgateway starts, such as an MCP server's `stdio` command, receives a
  secret in its `args` or `env` as text, unless the reference has `asPath`.
- A reference given as `config.idr.secrets.<name> // {asPath = true;}`
  supplies the file's path wherever it is, also where agentgateway would
  take text. Use it where a program that agentgateway starts wants a file,
  as an MCP server's `stdio` `env` variable that names a token file:
  `env.TOKEN_FILE = config.idr.secrets.tools-token // {asPath = true;};`.

Where agentgateway takes either, prefer the `file` field: the [UI](#ui)
shows its users a secret that the configuration holds as text.

### Deployments

agentgateway validates the configuration during the build with placeholders
for files on the machine. If agentgateway rejects the configuration, the
build leaves validation to the machine when the configuration names a URL
to fetch, uses only one half of a certificate and key pair from the machine,
uses a file on the machine other than a certificate, key or plain secret,
or holds a secret as text in a field other than `config.session.key`, a
database URL, or an API key, client secret or AWS key.
On the machine, agentgateway validates the configuration with the real files
before applying the change. If it rejects the configuration, the deployment
fails and the previous configuration keeps serving.
If a new process fails to start or does not become ready within 50 seconds,
the deployment fails. With `threadPerCore = true` throughout the deployment,
the previous process keeps serving with the previous configuration. Otherwise,
the previous process has already exited, so the service fails and is restarted.

IDR applies changes to the configuration without stopping the service. A
change to the unit itself restarts it: an update of nixpkgs or of the
supervisor, a changed `systemd.service` setting or `drainOnStop`, the first
Coraza route, the first mesh certificate or another data directory. A
restarting gateway lets its open requests finish within `drainOnStop`. It
refuses new connections until then and for the few seconds of its start;
with replicas and rolling restarts the others answer meanwhile.

- The running process applies changes to agentgateway fields outside `config`,
  to `config.modelCatalog` and `config.standardAttributes`, and to secrets
  referenced only outside `config`.
- A change to any other `config` field, to `package`, `args` or
  `threadPerCore`, or to any secret used in `config` (even as a file) starts a
  new process. With `threadPerCore = true`, the old process serves until the
  new one is ready, and the gateway accepts connections throughout. The old
  process then finishes its open requests and streams within `drainOnStop`.
  What is still open at that deadline is cut, as is the event stream of an
  MCP client that stays connected. With `threadPerCore = false`,
  the old process ends its connections within `drainOnStop` and exits
  first. The service cannot answer requests until the new process is ready.
  Rolling restarts do not coordinate this, as it is a reload and no restart
  of the service: replicas that get the change in one deployment can stop
  answering together. Keep `threadPerCore = true` where the others must
  answer meanwhile.
  When a deployment changes `threadPerCore` in either direction, the old
  process also ends its connections and exits before the new one starts,
  which waits up to 70 seconds until the connections that the old one closed
  release its ports. Rolling restarts do not coordinate this change either.

### Monitoring

A [telemetry collector](../telemetry/README.md) on the machine reads the metrics at
`config.statsAddr`, unless that has a host name other than `localhost`. The
statistics are those of the process that serves, also while a new one takes
over.

With [Mimir rules](../mimir/README.md#rules-and-alerts), the
[default alerts](../telemetry/README.md#alerts) name the machine and
service. `IdrAgentgatewayConfigRefused` fires when the gateway has kept
serving the previous configuration for five minutes after refusing a change.

The `idr-agentgateway-traffic` group checks the last ten minutes. Each
condition must hold for 15 minutes. Counts start at the first reading
of each counter.

| Alert | Condition |
|---|---|
| `IdrAgentgatewayRequestsFailing` | At least five HTTP 5xx responses, exceeding 5% of requests to a backend on a route |
| `IdrAgentgatewayUpstreamThrottled` | At least five HTTP 429 responses from upstream, exceeding 5% of requests to a backend on a route |
| `IdrAgentgatewayRequestsShed` | At least five requests hit the concurrent request limit on one port |
| `IdrAgentgatewayConnectionsShed` | At least five connections hit the active connection limit on one port |
| `IdrAgentgatewayFirstTokenSlow` | A model takes over 30 seconds on average to return its first token, across at least 20 observations |

Several models can use the same route. Check the named backend for
failures or an exhausted quota. Configured direct responses, local access
denials and local rate limits do not count as upstream failures.
For capacity alerts, `bind` identifies where the limit applies.
First-token time measures the wait for the stream to start. Only
responses that report this timing count, under the model name that
agentgateway sends to the provider.

agentgateway logs to the journal under the identifier `agentgateway`, and its
supervisor under the service's unit.
