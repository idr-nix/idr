# Agent guide

Everything in the repository has a cost, whether code, a comment or a
guide: it has to be maintained, and it can introduce new issues. Before
adding or changing anything, weigh whether it is worth that cost.
Maintenance costs most where a change in one place has to be followed by
hand in another. Point out a maintenance cost that is not necessary where
you see one.

## Module design

These rules apply to every kind of module. The kinds below add their own.

- An option that takes a secret has the type `top.idr-lib.types.secret`, and
  its module lists the value in `idr.secrets-used`, so that the machine
  provides a secret that was written in place.
- Prefer declarative configuration. Leave a step to the operator only with a
  good reason.
- A secret never enters the Nix store. It reaches a service at runtime, as a
  file.
- A secret holds only what is secret. A host, a user name or a key's name
  stays in Nix, where a search finds it and a change needs no SOPS edit.
  Where an application reads such settings from the secret's file, as in a
  connection string, the module also takes the secret alone. Guides show
  that form.
- Machines that a change affects are deployed together. A design tolerates
  short races between them and requires no deploy order.
- Prefer to rotate a secret in one ordinary deployment of running machines.
  Where rotation requires successive configuration changes, describe each
  in the guide and say when it is safe to proceed to the next. Design for
  no downtime throughout the rotation, whatever the order and the gap
  between the machines' deploys.
- A machine starts from what it already has. Do not make startup depend on
  outside provisioning, such as issuing a certificate at boot.
- Follow a change through to the running program. Check what it reads only
  at startup, what it refreshes and what it keeps in its own state. Let it
  pick up the change itself where it can. Otherwise prefer a reload to a
  restart.
- A mesh address can change while the workload runs on the same machine.
  Distinguish a change of the workload's own address from a change of a
  peer's address or of the DNS resolvers. If a client retries and resolves
  the peer's name again, do not reload or restart it for that address
  change. For units that bind or advertise their own address or read their
  resolvers only at startup, see `nix/mesh/README.md`.
- A unit that restarts for a changed secret is listed with the secret's
  restart target in `idr.secrets-restarts`, of its modular service or of the
  machine. As a part of the target, a deployment would not wait for it, and
  its instances on one machine could not restart by turns. A program that
  writes a file that is a secret restarts the units listed for the file
  itself, and reloads the file's reload target.
- The default machine resets its root filesystem at every boot and keeps
  only what Impermanence preserves. Declare the state a service must keep,
  as `nix/preset/README.md` describes.
- A service runs as a `DynamicUser` unless it cannot.
- Nothing is reachable until it is declared: a module opens no port and
  grants no access by default.
- A workload exchanges traffic with the outside world, in either direction,
  through a gateway: a module made for that traffic, such as Envoy's
  gateways for HTTP and other TCP, or the SIP gateway for calls.
  `idr.network.links.physical.routes` and
  `idr.network.links.physical.publish` are for gateways. A default or a
  guide's example gives them to another workload only for traffic that no
  gateway can carry, and says why: that the workload must reach an address
  is not a reason.
- Refuse a configuration that cannot work before it is deployed: with a
  cheap assertion at evaluation, or at build time when the check is heavy.
  Evaluation time is critical, so keep heavy work off the evaluation path.
  Check at runtime only what needs secrets or the machine's state at runtime.
- Account for the cost of recurring work across all workloads sharing a
  machine. Coalesce notifications, reconcile only affected resources and
  their dependencies, and retain a way to recover from missed events.
  An incomplete observation never proves absence.
- With monitoring enabled, critical operations expose their frequency,
  scope, duration and resource consumption by default. Trace individual
  phases and waits. Alert on excessive cost and delay even when operations
  succeed. Telemetry delivery must not hold up the operation.

### Framework features

Features that are not tied to one application, such as team input, secrets,
key rotation, backups and the mesh, are the heart of this project. They shape
the developer experience, locally and in managing production, and they reach
every project: what the framework provides becomes the standard among
projects.

- Quality comes first. It is fine to spend far more effort on the design
  than on the implementation.
- A feature does not know its users. It stays generic, and the module that
  uses it adapts.
- Their options are our own design. Many options with defaults are fine as
  long as each is meaningful.

### Modules for upstream applications

A module that runs an upstream application should allow almost every use case
the application itself allows.

- Prefer the application's own configuration format, written as Nix attributes
  (`idr.envoy.resources`, `idr.authelia.settings`), over an option structure
  of our own. Reflecting the upstream format needs far less maintenance than
  a comprehensive set of Nix options.
- Where the application takes a secret, accept a secret in its place, also
  inside the application's settings (`top.idr-lib.types.settingsSecret`),
  and pass it in a form the application already supports, such as a file
  path.
- Verbose configuration is fine when the upstream format is verbose.
- Do not add restrictions that upstream does not have unless they are
  necessary.

### Cross-machine modules

A service can declare what its counterpart on another machine needs and
offer it as a module in its own configuration, as
`idr.mesh.peers.<id>.module` and `idr.envoy.gateways.<name>.module` do. The
counterpart imports that module.

- Users pass a secret of another machine as it is. A module that knows that
  a secret belongs to another machine, or that hands one to another machine,
  gives it a name of its own there: with an option of type
  `top.idr-lib.types.sharedSecret`, or of type
  `top.idr-lib.types.secretSource` if only the other machine reads it, or
  with `top.idr-lib.secretSourceOf`.
- One role takes what another declares through Nix attributes, never by a
  path into the other role's folder: its IDs from
  `top.self.idr.meta.roles.<role>`, its configuration from
  `top.self.nixosConfigurations.<machine>.config`.
- A feature with parts in several services is declared once, as options of
  one of them, and that service offers the others their parts. Do not write
  a function whose declaration every one of these roles has to evaluate. A
  part that is a module for another machine is built with that machine's
  packages.

### Clusters and replicas

- Prefer a cluster that forms and grows by starting more machines with
  the same configuration. Require a setting per machine only where the
  application or the placement of its data needs one.
- Where members need persistent identities, use the mesh's named
  instances. Keep a member's identity with its data. Several instances
  can share a machine and its host name.
- Distinguish the first start of a cluster from the return of an existing
  one. An empty data directory or the absence of reachable peers alone
  proves neither. Concurrent starts must agree on one cluster.
- A member that disappears may return. Its absence alone is no reason
  to discard its data or give its identity to another member.
- A guide describes how to add, replace and retire members, what state
  to preserve, and which operations remain manual.

### Project modules and roles

`docs/concepts.md` and `docs/mk-module.md` describe these for users. The key
rules:

- A setting lives where it varies. The machine holds its network, disks and
  enabled roles; a role holds an environment's services, domains and secrets;
  a reusable module holds neither and exposes options for them.
- A role defines its services and exposes options for what differs between
  machines. A machine only enables the role and sets those options.
- A role declares its ID and the mesh IDs of its services, as `<service>Id`,
  in `idr.meta.roles.<role>` in its `flake-module.nix`. Nothing else writes
  such an ID as a literal, and the role ID is not a mesh ID.
- Everything must be able to share a machine: roles of several projects, and
  several instances of a module. Every name that a role claims on the whole
  machine ends in the role's ID: `<name>-<role ID>` for a modular service, a
  network namespace, a mesh template, a plain unit, a secret of the machine,
  a user or group, a dataset or a data directory. Where a name must be
  short, part of the ID. A role that shares one on purpose composes the name
  from the owner's metadata. Keep ports and data directories configurable.
- A role is self-contained. It shares no file and no configuration with
  another role, also when the two are almost alike, as the roles of two
  environments are.
- A SOPS file lives in the directory of the role or the machine that owns
  its secrets: IDR generates recipients only there. Where a service names a
  secret that only machines of another role read, that role declares it in
  its `flake-module.nix`, and the service takes
  `top.config.idr.secrets.<name>`.
- Guides show roles in this form, as `docs/mk-role.md` describes it.

## Documentation

A module's guide is the `README.md` in its folder; guides that span modules
are in `docs/`. Link a new guide from `SUMMARY.md` and from the list in the
root `README.md`. A guide links to a file other than Markdown, such as a
check, only if `idr.documentation.assets` in `flake.nix` lists it.

- Guides cover usage, and all of it: what to configure, examples and the
  rules of normal operation. Keep them concise.
- Everything else stays in the source: internals, rationale, edge cases and
  recovery from abnormal situations. A guide seldom says what evaluation
  refuses or requires: a reader who configures it wrongly reads that in the
  error, and the example shows the right way. It says so where knowing it
  early keeps the reader from a design that cannot work. Nor does it repeat
  an option description.
- Examples contain their surrounding code, so that the reader sees where the
  configuration goes.
- Every option has a description. The generated option reference is part of
  the documentation.
- Where an option's default depends on configuration that may be absent
  when generating the option reference, give it a `defaultText`.
- Document a new option where the guide already shows its neighbours: a line
  in the existing example and a sentence. Add a section only for a new use.

## Comments

- Comment only what the code cannot say itself, such as the reason for a
  decision or a constraint that is not visible in it. Self-describing names
  are usually enough, and a few lines that are easy to understand need no
  comment.
- Write a comment for a reader who has only the repository. It describes the
  code as it is, not how it came about: no account of what was tried, changed
  or asked for while writing it.

## Implementation

- Do not change behaviour that the task does not ask about.
- Avoid a subprocess, network request or full inventory decode per resource
  in frequent operations. Batch queries, reuse observations while valid
  and bound concurrency. Prefer existing shared readers. Introduce
  lower-level APIs for a measured benefit.
- Write programs in Haskell and small glue in Nushell, using Nushell's
  builtins in preference to external tools. Do not add Bash scripts. Another
  language is fine where a dependency requires it, as Go for the Coraza
  processor. The test script of a NixOS check is in Python, the native
  language of the NixOS test framework.
- Let types carry correctness: make illegal states unrepresentable, and
  prove the properties that safety depends on in Agda. Do not write unit
  tests for programs.
- Test end to end with NixOS checks, and keep them few: extend an existing
  scenario before adding a check. Checks stay in the Nix sandbox and simulate
  external parties inside their VMs.
- The flake modules under `nix/idr` run in every project that uses IDR.
  Define there only what a project gets. What IDR alone provides, such as an
  exported module, a package, a reminder or a check, is defined in a flake
  module outside `nix/idr`, or in `flake.nix`.
- Keep checks beside the modules they exercise, and import them in the
  module's own `flake-module.nix`. For the checks of the features under
  `nix/idr` that is `nix/testing/flake-module.nix`.
- Exercise the transition the feature promises to handle. Force the
  relevant value to change and verify that it did. Where possible, make
  the old value unusable. Verify the result through the service that
  depends on it, including the survival of existing data.
- A check's test script passes within five minutes on an otherwise idle
  machine. The fixtures it builds on are not counted.
- Do not change what real machines get in order to make a check pass or run
  faster. Settings for tests stay in the check.
- A check runs with the defaults that real machines get. Do not turn a
  default off in a check to make it pass.
- Prefer what upstream provides, such as an option, a flag or a newer
  version, over a patch or a compatibility layer of our own.
- A workaround that should go away, such as a patch, a pin or an override,
  gets an `idr.reminders` entry that says what to check and how to remove
  it.
- A package we build is declared under `idr.packages`, and its update script
  works: `idr-update-packages <name>` updates it.
- A file of our own format that a program keeps for a later run names its
  format version. Files that an upstream application writes need none.

## Building and checking

- Profile performance changes before and after at representative scale.
  Measure elapsed time, CPU consumption including child processes, and
  the number of expensive operations.
- Exercise idle behaviour, unchanged deployments, unrelated events and
  actual drift. Verify which resources were touched as well as which were
  repaired. Prefer deterministic work counts for performance regression
  checks.
- Tools come from the development shell. Use `nix develop -c <command>` when
  direnv has not loaded it.
- Nix evaluates only files that Git tracks. Run `git add` on a new file
  before building.
- Format the files you changed: `nix fmt -- <paths>`.
- Build a check with `nix build -L .#checks.<system>.<name>`. Run the checks
  that exercise what changed, not the whole set: there are over a hundred,
  most of them VM tests.
- Do not rerun checks for a change that cannot alter their result: an edit
  to comments, or a commit of content that already passed.
- Do not rerun a VM check to test a guess. Build its interactive driver
  (`.#checks.<system>.<name>.driverInteractive`) and try the guess on the
  running machines.

## Reviews

- Report only issues with real consequences for a user or an operator, each
  with the concrete case in which it shows.
- Do not apply findings blindly. Weigh the size of each fix against the
  impact of the issue: a large change for a rare or minor case tends to
  introduce new issues. Look for a smaller fix, or leave the case as it is
  and say so.
