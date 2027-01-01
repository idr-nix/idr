## Forgejo Runner

Enable Actions in the [Forgejo](../forgejo/README.md) repository. IDR
polls Forgejo for waiting jobs and registers an
[ephemeral runner](https://forgejo.org/docs/v17.0/admin/actions/security/#ephemeral-runners)
for each matching attempt. The runner claims that attempt, runs its
steps and reports their logs and result to Forgejo.

### Run trusted workflows locally

Use local execution only for code you trust with the worker machine and
its network access. Each job runs as a separate dynamic user with private
temporary files. Host steps share the machine's kernel.

In Forgejo, create an [access token](https://forgejo.org/docs/v17.0/user/authentication/token-scope/)
under **Settings → Applications**. Use an account with the ownership
rights below and a token that permits administrative operations. Store
only the token in the [SOPS file](../secrets/README.md#read-a-sops-secret).

| Choose one scope | Token owner | Permission |
| --- | --- | --- |
| `scope.repository = "acme/site";` | Repository owner | `write:repository` |
| `scope.organization = "acme";` | Organization owner | `write:organization` |
| `scope.user = true;` | Owner of the personal repositories | `write:user` |
| `scope.global = true;` | Site administrator | `write:admin` |

Here the [Envoy ingress](../envoy/README.md#gateways) serves
`git.example.com` over HTTPS. Give the dispatcher its own mesh ID in the
role's [metadata](../../docs/mk-role.md#role-metadata) and allow it to
reach the ingress.

```nix
# nix/role/ci/flake-module.nix
idr.meta.roles.ci.buildsId = "b0b0b0b0b0b0";
```

```nix
# In the ci role on ci1
system.services."builds-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.forgejo-runner];
  idr.mesh.id = meta.buildsId;
  idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId} = {
    names = ["git.example.com"];
    psk = {sopsFile = ./ci-ingress.enc.json; key = "psk"; generate.wireguard.psk = true;};
  };
  idr.forgejo-runner = {
    url = "https://git.example.com/";
    scope.repository = "acme/site";
    token = {sopsFile = ./ci.enc.json; key = "forgejo-api";};
    capacity = 4;
    pollInterval = 5;
    settings.runner = {
      labels = ["linux:host"];
      timeout = "2h";
    };
  };
  systemd.services."job@".serviceConfig = {
    MemoryMax = "4G";
    CPUQuota = "200%";
  };
};

# In the ingress service, ci is top.self.idr.meta.roles.ci.
imports = [
  top.self.nixosConfigurations.ci1.config.system.services."builds-${ci.id}".idr.mesh.peers.${meta.ingressId}.module
];
idr.mesh.peers.${ci.buildsId}.inbound.https = {proto = "tcp"; port = 443;};
```

Outside the mesh, put the dispatcher in a
[private network namespace](../network/README.md#place-a-service) with
`idr.network.join`. Local jobs use the dispatcher's network. Grant access
to external actions and dependencies through an [egress gateway](../envoy/README.md#gateways).

Commit a workflow such as `.forgejo/workflows/check.yml` in `acme/site`.

```yaml
on: push
jobs:
  check:
    runs-on: linux
    steps:
      - run: git --version
```

Use [Forgejo Runner settings](https://forgejo.org/docs/v17.0/admin/actions/configuration/)
in `settings`. Set `packages` to replace the tools on the runner's
`PATH` and `package` to use a compatible runner build. The dispatcher
supplies the server connection. Caching is off by default. To reuse
dependencies across jobs, connect the pool to a
[Forgejo Runner cache](../forgejo-runner-cache/README.md).
The job can read every [secret](../secrets/README.md#secrets-in-module-options)
in its settings. Use Actions secrets for credentials specific to a
repository. Only the dispatcher receives the API token.

### Wake the dispatcher with a webhook

By default the dispatcher needs only outbound access. It checks Forgejo
every `pollInterval` seconds, five by default. To reduce idle polling,
let Forgejo send [job events](https://forgejo.org/2026-10-release-v17-0/#webhook-notifications-for-workflow-jobs)
to the dispatcher over the mesh.

```nix
# In the builds service, written as {config, ...}: { ... }
idr.forgejo-runner.webhook = {
  address = "::";
  port = 9700;
  secrets = [{sopsFile = ./webhook.enc.json; key = "hook";}];
  idleInterval = 300;
};
idr.mesh.peers.${top.self.idr.meta.roles.forge.forgeId} = {
  psk = {sopsFile = ./ci-forge.enc.json; key = "psk"; generate.wireguard.psk = true;};
  inbound.webhook = {proto = "tcp"; inherit (config.idr.forgejo-runner.webhook) port;};
};

# In the forge service, ci is top.self.idr.meta.roles.ci.
imports = [
  top.self.nixosConfigurations.ci1.config.system.services."builds-${ci.id}".idr.mesh.peers.${meta.forgeId}.module
];
idr.forgejo.settings.webhook.ALLOWED_HOST_LIST = "${ci.buildsId}.mesh";
```

Keep other allowed webhook destinations in the comma-separated list. If
using a [webhook proxy](../forgejo/README.md#outbound-connections), set
`webhook.PROXY_HOSTS` to just the external destinations so the mesh name
stays direct. For Forgejo in the same private namespace, omit the mesh
grant and use the listener's default address, `127.0.0.1`, in both the
allow list and the webhook URL.

As a repository administrator, add an active **Forgejo** webhook under
**Settings → Webhooks**. Use `POST`, `application/json` and
`http://<id>.mesh:9700/webhook` with the dispatcher's mesh ID.
Set **Secret** to the value of `hook` in the SOPS file. Under **Custom
events → Workflow job events**, select **Waiting** (`workflow_job_waiting`)
and **Cancelled** (`workflow_job_cancelled`).

The dispatcher verifies each signature, combines bursts of notifications
and checks Forgejo's queue at most once per second. It checks again as
slots become free and keeps polling at `pollInterval` while busy. When
idle it polls every `idleInterval` seconds to recover missed events.

To rotate the webhook secret, add the new value alongside the old one in
`secrets` and deploy. Once all dispatchers accept both, update Forgejo's
webhook. Verify a successful delivery in the webhook history before
removing the old secret and deploying again.

### Supply an executor

The executor receives the command for a whole job. This example lowers
the scheduling priority of local builds.

```nix
# In the builds service. The role module takes pkgs as an argument.
idr.forgejo-runner.executor = {argv, ...}:
  ["${pkgs.coreutils}/bin/nice" "-n" "10"] ++ argv;
```

To run remotely, supply a function returning the command and arguments
of a foreground scheduler client. The function receives these fields.

- `argv` runs the worker. Make its Nix closure available on the allocated
  machine and run the command once, preserving argument boundaries.
- `inputs` lists files relative to the client's working directory. Stage
  only these files in a fresh private directory, run `argv` there and
  remove them on completion or cancellation. They contain the single-job
  credential and rendered settings. Keep them out of logs and artifacts.
- For queue monitoring, invoke `onAccepted` with the scheduler job ID
  (1–256 printable ASCII characters) on acceptance and `onStarted`
  without arguments when the allocation starts. Run both callbacks on
  the submitting machine in the client's service.

Both callbacks are optional. Without them IDR cannot measure scheduler
waits and may withdraw an allocation on restart until the runner connects.
The runner sends step logs and status directly to Forgejo.

Keep the client attached, stream output and return the worker's exit
status. Use exit code `1` for the client's own failures. IDR counts `2`
as a runner that received no task. On `SIGTERM`, cancel the submission
and wait for cleanup. IDR allows the client 15 seconds to exit.

The worker must reach Forgejo independently. Set `workerUrl` if it
uses another address. Forgejo still uses its canonical `server.ROOT_URL`
for v4 artifact transfers and OIDC. Route that hostname through the
ingress if the worker needs those features.

The worker receives the workflow and its Actions secrets from Forgejo
when it claims the job. Check out the repository in the workflow. Upload
[artifacts](https://forgejo.org/docs/v17.0/user/actions/advanced-features/#artifacts)
or write them to shared storage in a required step before the worker
exits. The executor can then discard the working directory. A runner
can exit successfully after reporting a failed workflow to Forgejo.

For Nix builds, see how to [give local jobs a Nix daemon](../nix-daemon/README.md).

### Operation

A slot in `capacity` stays occupied from submission through completion,
including time in a scheduler queue. Forgejo shows the job as waiting until the
runner claims it. The execution timeout starts at pickup. Forgejo's
[ABANDONED_JOB_TIMEOUT](https://forgejo.org/docs/v17.0/admin/config-cheat-sheet/#actions-actions)
limits waiting separately, by default to 24 hours.

Use one active dispatcher per scope and label set to avoid duplicate
submissions. Overlapping dispatchers can submit the same attempt. Forgejo
allows only one claim. IDR withdraws a queued submission when another
runner claims the attempt or the job is cancelled.

To rotate the token, issue a second one, replace the SOPS value and
deploy. Verify a job on each dispatcher before revoking the old token.
A dispatcher restart stops new submissions, withdraws queued work and
waits for running jobs. Allow for that wait in the
[deployment timeout](../../docs/deployment.md#connection-settings-and-timeouts)
and in `systemd.service.serviceConfig.TimeoutStopSec` (three hours by default).
Stop `builds-<role-id>.service` before retiring it.

Check `journalctl -u builds-<role-id>.service -u 'builds-<role-id>-job@*.service'`
for submissions and executor output. Check the Actions page for workflow
results. With [monitoring](../../docs/monitoring.md), alerts cover
stalled or slow polling, long queue waits, dispatcher CPU usage and
repeated executor errors.
