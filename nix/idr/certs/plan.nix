# Each generating project is the sole writer of its fields. A declaration
# repeated by replicas still results in one issuance in the owning checkout.
{
  lib,
  idr-lib,
  self,
  secrets,
}: let
  machines = self.nixosConfigurations or {};
  inherit (idr-lib.lab) infix;
  prefix = "${self}/";
  local = file: lib.hasPrefix prefix (toString file);
  relative = file: lib.removePrefix prefix (toString file);
  issuer = ref:
    assert lib.assertMsg (local ref.file) "A private certificate must be issued in its authority's project.";
      job {
        inherit (ref) key;
        file = relative ref.file;
      };
  recipeFor = lib.mapAttrs (kind: settings:
    if kind == "ca" || kind == "certificate"
    then settings // {issuer = lib.mapNullable issuer settings.issuer;}
    else settings);
  # An external receiver cannot request preparation in the owner's
  # checkout. Check published metadata before relying on its history.
  remote = g: let
    saved = lib.importJSON g.file;
    stamp = saved."${g.key}_generation_unencrypted" or {};
  in
    assert lib.assertMsg (!(g.password or false) || !g.next || saved ? "${g.key}_next")
    "A remote verifier needs ${g.key}_next. Declare nextOf for ${g.key} in the owning project and deploy the prepared value before promoting it.";
    assert lib.assertMsg (!(g.login or false) || stamp ? loginBase)
    "Declare the rotating login for ${g.key} in the owning project before deploying it to this consumer.";
    assert lib.assertMsg (!(g ? retainFor) || ((stamp.history or false) && (g.public || (stamp.retainPrivate or false)) && (stamp.retainFor or 0) >= g.retainFor))
    "Declare previousOf for ${g.key} in its owning project with retainFor of at least ${toString (g.retainFor or 0)} seconds. Publish the history before deploying its consumers."; [];
  select = node: declarations:
    lib.concatMap (g:
      if local g.file
      then [
        ({
            file = relative g.file;
            inherit node;
            inherit (g) key next;
            login = g.login or false;
          }
          // lib.optionalAttrs (g ? generate) {
            generate = recipeFor g.generate;
            inherit (g) rotate;
            public = g.public or false;
          }
          // lib.optionalAttrs (g.written or false) {written = true;}
          // lib.optionalAttrs (g ? retainFor) {inherit (g) retainFor public;})
      ]
      else if lib.hasSuffix ".json" (toString g.file)
      then remote g
      else [])
    declarations;
  declared =
    select null (lib.concatMap (s: idr-lib.secretGenerationRequests s.source) (lib.attrValues secrets))
    ++ lib.concatLists (lib.mapAttrsToList (node: machine:
      select node (machine.config.idr.secrets-generators or []))
    machines);

  # Access changes are signed once, in the checkout holding the authority.
  # Only public declarations are exported to the enrolled machines.
  enrolled = lib.concatMap (m: let
    mesh = m.config.idr.mesh or {};
  in
    lib.optionals (mesh.enable or false)
    (lib.concatMap (c: lib.optional (c.access ? signed) c.access.signed)
      (lib.attrValues (mesh.etcd or {})))) (lib.attrValues machines);
  groups = lib.groupBy (s: issuer s.authority) (lib.filter (s: local s.authority.file) enrolled);
  grantsFor = name: let
    grants = map (s: s.grant) groups.${name};
    first = lib.head grants;
  in
    assert lib.assertMsg (lib.allUnique (map (g: g.machine) grants) && lib.allUnique (map (g: g.user) grants)) "Duplicate machine or etcd account for ${name}.";
    assert lib.assertMsg (lib.all (g: g.cluster == first.cluster && g.ipv6Prefix == first.ipv6Prefix) grants) "Use a separate signing key for each mesh.";
      lib.listToAttrs (map (g: lib.nameValuePair g.machine g) grants);
  # The current key signs every change. Older controllers must already
  # trust its successor and new controllers need the outgoing public key.
  signing =
    lib.mapAttrsToList (name: members: let
      authority = (lib.head members).authority;
    in {
      file = relative authority.file;
      inherit (authority) key;
      node = null;
      next = true;
      public = true;
      retainFor = 172800;
    })
    groups;

  # Follow derived inputs too. A blocked consumer may be on another host
  # or import just the SOPS source, without the owner's generation recipe.
  affected = reason: secret: let
    source = secret.source or secret;
  in
    if (source.rotationKey or null) != null
    then
      assert lib.assertMsg (local source.rotationKey.file || !(source.rotationKey.rotates or false))
      "Set rotate = null for ${source.rotationKey.key} in its owning project. ${reason}";
        lib.optional (local source.rotationKey.file) "${relative source.rotationKey.file}#${source.rotationKey.key}"
    else if (source.sopsFile or null) != null
    # A secret that is a whole file has no field.
    then lib.optional (local source.sopsFile && (source.key or null) != null) "${relative source.sopsFile}#${source.key}"
    else lib.concatMap (affected reason) (idr-lib.secretInputs source);
  blocks = lib.groupBy (x: x.field) (lib.concatMap (machine:
    lib.concatMap (b:
      map (field: {
        inherit field;
        inherit (b) reason;
      }) (affected b.reason b.secret))
    (machine.config.idr.secrets-rotation-blocked or [])) (lib.attrValues machines));
  machineFields = lib.concatMap (machine: let
    preset = machine.config.idr.preset.base or {};
    file = preset.defaultSopsFile or null;
    disk = preset.preFormatFiles."/disk-key.txt" or null;
  in
    lib.optionals (file != null && local file)
    (map (key: "${relative file}#${key}") [
      "ssh_host_ed25519_key"
      "initrd_ssh_host_ed25519_key"
      "root_password"
      "lan_discovery_ed25519_key"
    ])
    ++ lib.optionals (disk != null) (affected "The disk key has its own rotation procedure." disk)) (lib.attrValues machines);
  combine = name: group: let
    owners = lib.filter (r: r ? generate) group;
    first = lib.head owners;
    inherit (first) key file generate;
    recipe = r: {inherit (r) generate rotate public;};
    histories = lib.filter (r: r ? retainFor) group;
  in
    assert lib.assertMsg (owners != []) "Declare the generator for ${name} in the owning project before requesting its next value.";
    assert lib.assertMsg (!(groups ? ${name}) || ((generate.ssh.type or null) == "ed25519" && lib.hasSuffix ".${infix}.json" file))
    "Mesh authority ${name} needs a generated Ed25519 SSH key in a JSON SOPS file.";
    assert lib.assertMsg (lib.all (r: recipe r == recipe first) owners) "Conflicting generators or rotation policies for ${name}.";
    assert lib.assertMsg (key != "" && key != "sops" && !(lib.hasInfix "/" key) && !(lib.hasSuffix "_unencrypted" key)) "Choose a single private SOPS field for ${name}.";
    assert lib.assertMsg (lib.hasSuffix ".${infix}.json" file || lib.hasSuffix ".${infix}.yaml" file) "Use an .${infix}.json or .${infix}.yaml file for ${name}.";
    assert lib.assertMsg (!(generate ? nixSigningKey) || lib.hasSuffix ".${infix}.json" file) "Nix signing keys need a JSON SOPS file for published trust: ${name}.";
    assert lib.assertMsg (!(generate ? ca) || lib.hasSuffix ".${infix}.json" file) "A certificate authority needs a JSON SOPS file for its public certificate: ${name}.";
    assert lib.assertMsg (!(generate ? acme) || (generate.acme.email != "" && generate.acme.domains != [])) "Set ACME email and domains for ${name}.";
      first
      // lib.optionalAttrs (groups ? ${name}) {meshAccess = grantsFor name;}
      // {
        nodes = lib.unique (lib.filter (n: n != null) (map (g: g.node) group));
        next = lib.any (g: g.next) group || (generate ? nixSigningKey && first.rotate != null);
        login = lib.any (g: g.login or false) group;
        retainFor = lib.foldl' lib.max 0 (map (g: g.retainFor) histories);
        retainPrivate = lib.any (g: !g.public) histories;
        blocked = lib.unique (lib.concatMap (field: map (b: b.reason) (blocks.${field} or [])) ([name] ++ outputs first));
      };
  job = d: "${d.file}#${d.key}";
  rules = map (r: removeAttrs r ["node"]) (lib.mapAttrsToList combine (lib.groupBy job (declared ++ signing)));
  # Reserve the next field even while unused. Its removal must never consume
  # another generator's current credential.
  outputs = r: let
    suffixes =
      if r.generate ? ca
      then ["_ca_key" "_next_ca_key"]
      else if r.generate ? acme || r.generate ? certificate
      then ["_cert_key" "_cert" "_cert_pem"] ++ lib.optional (r.generate ? certificate) "_leaf"
      else ["" "_next"] ++ lib.optional (r.retainPrivate or false) "_previous";
  in
    map (suffix: job r + suffix) suffixes;
  allFields = lib.concatMap outputs rules;
  certificate = r: let
    ca = r.generate ? ca;
    settings = r.generate.ca or r.generate.certificate or r.generate.acme;
  in
    lib.nameValuePair (job r) ({
        inherit ca;
        private = ca || r.generate ? certificate;
        name = r.key;
        sopsFile = r.file;
        inherit (r) next rotate blocked;
      }
      // settings);
  specs = lib.listToAttrs (map certificate (lib.filter (r: r.generate ? acme || r.generate ? ca || r.generate ? certificate) rules));
  # A machine that issues leaves between deployments can outlive the
  # credentials recorded by the operator. Carry its requirement up every CA.
  lifetime = ref: seconds: let
    parent = specs.${ref}.issuer or null;
  in
    [{inherit ref seconds;}] ++ lib.optionals (parent != null) (lifetime parent seconds);
  localIssuers = lib.groupBy (r: r.ref) (lib.concatMap (m:
    lib.concatMap (r: lib.optionals (local r.file) (lifetime (issuer r) r.seconds))
    (m.config.idr.secrets-issuer-retention or [])) (lib.attrValues machines));
  certificates = lib.mapAttrs (ref: c:
    c
    // lib.optionalAttrs (c.ca && localIssuers ? ${ref}) {
      issuerRetention = lib.foldl' lib.max 0 (map (r: r.seconds) localIssuers.${ref});
    })
  specs;
  checkChain = path: ref: let
    parent = specs.${ref}.issuer or null;
  in
    parent
    == null
    || (
      assert lib.assertMsg (specs.${parent}.ca or false) "Declare the issuing authority ${parent} of ${ref} in this project.";
      assert lib.assertMsg (!(lib.elem parent path)) "Cycle in private certificate issuers: ${lib.concatStringsSep " -> " (path ++ [parent])}.";
        checkChain (path ++ [parent]) parent
    );
in
  # A consuming project may have no generators of its own.
  assert builtins.seq blocks true;
  assert lib.assertMsg (lib.allUnique allFields && lib.intersectLists machineFields allFields == []) "Generated secret outputs overlap one another or an existing machine key.";
  assert lib.all (ref: checkChain [ref] ref) (lib.attrNames specs); {
    inherit rules certificates;
  }
