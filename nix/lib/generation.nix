# Resolve declarations into ordinary secret sources. The generation recipe
# stays in the owning project; exporting a reference exports just one output.
{
  lib,
  idr-lib,
}: let
  inherit (lib) mkOption types;
  optional = type: description:
    mkOption {
      type = types.nullOr type;
      default = null;
      inherit description;
    };
  reference = types.addCheck idr-lib.types.secret idr-lib.isSecret;
  relation = description:
    (optional reference description) // {visible = "shallow";};
  one = options: description: optional (types.submodule {inherit options;}) description;
  domains = mkOption {
    type = types.listOf types.str;
    default = [];
    description = "Certificate names, or the permitted DNS names and IP addresses of a CA. An empty CA list allows all names.";
  };
  renewAfter = days:
    mkOption {
      type = types.ints.positive;
      default = days;
      description = "Days after issuance at which the certificate is due for renewal.";
    };
  names = description:
    mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      inherit description;
    };
  subject = {
    commonName = optional types.nonEmptyStr "Subject common name. Use subjectAltNames for server names.";
    organizations = names "Organization names in the subject.";
    subjectAltNames = mkOption {
      type = types.submodule {
        options = {
          dns = names "DNS names.";
          ips = names "IP addresses.";
          uris = names "Uniform resource identifiers.";
          emails = names "Email addresses.";
        };
      };
      default = {};
      description = "Subject alternative names in the issued certificate.";
    };
  };
  issuer = required:
    mkOption ({
        description =
          if required
          then "The private CA secret that issues this certificate."
          else "The parent CA secret for an intermediate authority. Leave null for a self-signed root.";
        type =
          if required
          then reference
          else types.nullOr reference;
        visible = "shallow";
        # Keep only the reference. In particular, a client certificate never
        # makes its machine a recipient of the issuer's private key.
        apply = lib.mapNullable (secret: let
          g = secret.generation or null;
        in
          if !(g ? generate.ca) || g.part != "private" || g.next
          then throw "A private certificate issuer must be the current key declared with generate.ca."
          else {inherit (g) file key;});
      }
      // lib.optionalAttrs (!required) {default = null;});
  choices = {
    password = one {
      length = mkOption {
        type = types.ints.positive;
        default = 64;
        description = "Number of alphanumeric characters.";
      };
    } "Generate a random password.";
    random = one {
      bytes = mkOption {
        type = types.ints.positive;
        default = 32;
        description = "Random bytes to encode.";
      };
      encoding = mkOption {
        type = types.enum ["hex" "base64"];
        default = "hex";
        description = "Text encoding of the random bytes.";
      };
    } "Generate encoded random bytes.";
    ssh = one {
      type = mkOption {
        type = types.enum ["ed25519" "rsa" "ecdsa"];
        default = "ed25519";
        description = "Key type for ssh-keygen.";
      };
    } "Generate an OpenSSH key pair.";
    wireguard = one {psk = lib.mkEnableOption "a preshared key instead of a WireGuard key pair";} "Generate WireGuard key material.";
    nixSigningKey = one {
      name = mkOption {
        type = types.nonEmptyStr;
        description = "Name prefix for Nix binary cache signing keys. Each issuance gets a distinct suffix.";
      };
    } "Generate a Nix signing key. Keep earlier public keys trusted across rotations for previously signed paths until an emergency reset.";
    public = lib.mkEnableOption "a paired public identifier written by generate.script to $publicOut";
    script = optional types.lines ''
      Bash text run by the operator or CI when generating a credential.
      Write the exact value to $out. IDR_SLOT is current or next and
      IDR_REQUEST_ID identifies the request across retries. Read credentials
      from the runner's environment. With generate.public, also write
      one public line to $publicOut. The script itself is public.
    '';
    ca = one (subject
      // {
        inherit domains;
        issuer = issuer false;
        validDays = optional types.ints.positive "Lifetime of the CA certificate in days. Null requests the longest validity allowed by its issuer.";
        renewAfter = renewAfter 90;
        crossCertificates = mkOption {
          type = types.nullOr types.ints.unsigned;
          default = 1;
          description = "Number of preceding authorities reached by the presentation chain. Zero disables cross-signing and null keeps all available links.";
        };
        retainFor = mkOption {
          type = types.nullOr types.str;
          default = "48hr";
          description = "Minimum time to keep earlier public authorities in the trust bundle, as a Nushell duration. Null retains all generations.";
        };
      }) "Issue a root or intermediate certificate authority and its private key.";
    certificate = one (subject
      // {
        issuer = issuer true;
        validDays = mkOption {
          type = types.ints.positive;
          default = 90;
          description = "Lifetime of the end-entity certificate in days.";
        };
        renewAfter = renewAfter 30;
        usages = mkOption {
          type = types.nonEmptyListOf (types.enum ["server" "client"]);
          default = ["server"];
          description = "TLS authentication purposes of this certificate.";
        };
      }) "Issue a TLS certificate and private key through a private authority.";
    acme = one {
      inherit domains;
      renewAfter = renewAfter 30;
      email = mkOption {
        type = types.str;
        description = "ACME account contact email.";
      };
      acmeServer = optional types.str "ACME directory URL. Defaults to LEGO_SERVER or Let's Encrypt.";
      acmeRoot = optional types.path "Public root of the ACME directory's TLS connection.";
      legoFlags = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Additional Lego arguments including the challenge provider.";
      };
      envRename = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Mapping from provider variable names to variables in the calling environment.";
      };
    } "Issue a TLS certificate and private key through ACME.";
  };
  relations = {
    nextOf = relation "Prepare and expose the next credential, public key or CA certificate.";
    publicKeyOf = relation "Provide the public part of a generated key or the public identifier returned by a generator script.";
    certificateOf = relation "Provide the current private PKI certificate or the chain issued through ACME.";
    chainOf = relation "Provide the certificate and issuer chain to present to peers that trust the root.";
    issuerChainOf = relation "Provide the leaf and cross-certificates for peers that trust its immediate issuer directly.";
    trustBundleOf = relation "Provide the public trust bundle of a private authority, including retained and prepared certificates.";
    combinedPemOf = relation "Provide the generated certificate chain and its matching private key as one PEM.";
  };
  none = {
    generate = null;
    rotate = {};
    lab = {};
  };
  extras = lib.attrNames relations ++ lib.attrNames none;
  generator = description: optional (types.submodule {options = choices;}) description;
  # A script reads the operator's credentials and may create a credential at
  # a provider. Anyone can read a lab file, so a script only runs for a lab
  # value when lab.generate says so. Otherwise the declaration stays, for
  # what relates to it, and the lab value is written by hand.
  inLab = source:
    if !idr-lib.lab.enable
    then
      # rotate is then the schedule of the lab value alone.
      if source.generate == null && source.lab.generate != null
      then source // {rotate.interval = null;}
      else source
    else if source.lab.generate != null
    then source // {generate = source.lab.generate;}
    else source;
  written = source: idr-lib.lab.enable && source.lab.generate == null && (source.generate.script or null) != null;
  absent = source:
    source.exec == null && source.template == null && source.previousOf == null && source.secrets == {};
  named = options: lib.attrNames (lib.filterAttrs (_: v: v != null) options);
  invalid = name: reason: throw "idr.secrets.${name}: ${reason}";
  # A projection carries the identity of its issuer until the planner
  # coalesces all the references to the same output.
  resolve = name: source: let
    selected = lib.filter (field: source.${field} != null) (lib.attrNames relations);
    rel = lib.head selected;
    base = source.${rel}.generation or (invalid name "${rel} requires a generated secret.");
    generate = lib.filterAttrs (_: v: v != null) (removeAttrs source.generate ["public"]);
    owner =
      {
        inherit generate;
        inherit (source.generate) public;
        inherit (source) key rotate;
        file = source.sopsFile;
        next = false;
        part = "private";
      }
      // lib.optionalAttrs (written source) {written = true;};
    generation =
      if selected == []
      then
        if source.sopsFile == null || !(absent source)
        then invalid name "generate requires a SOPS file and cannot be combined with a runtime generator or previousOf."
        else if !lib.elem source.format [null "json" "yaml"]
        then invalid name "generated fields require JSON or YAML."
        else if source.generate.public && !(generate ? script)
        then invalid name "generate.public selects the public output of generate.script."
        else if lib.length (named generate) != 1
        then invalid name "choose exactly one generator."
        else owner
      else if lib.length selected != 1 || source.sopsFile != null || source.path != null || source.generate != null || !(absent source)
      then invalid name "a relation selects one existing output and cannot have another source."
      else if rel == "nextOf"
      then
        if base.next
        then invalid name "only one future generation can be prepared."
        else if base.generate ? acme || base.generate ? certificate
        then invalid name "prepare the signing authority for advance trust instead of a leaf certificate."
        else base // {next = true;}
      else if base.part != "private"
      then invalid name "${rel} needs the original key or its next generation."
      else base // {part = rel;};
    g = generation.generate;
    ca = g ? ca;
    leaf = g ? certificate || g ? acme;
    pair = g ? ssh || (g ? wireguard && !g.wireguard.psk) || g ? nixSigningKey || generation.public;
    public = lib.hasSuffix "_unencrypted" suffix;
    currentPrivate = !generation.next && generation.part == "private";
    file = generation.file;
    stem = generation.key + lib.optionalString generation.next "_next";
    suffix =
      if generation.part == "publicKeyOf"
      then
        if pair
        then "_pub_unencrypted"
        else invalid name "this generator has no public key."
      else if generation.part == "combinedPemOf"
      then
        if leaf
        then "_cert_pem"
        else invalid name "only an issued leaf certificate has a combined PEM."
      else if generation.part == "certificateOf"
      then
        if ca
        then "_ca_cert_unencrypted"
        else if g ? certificate
        then "_leaf"
        else if g ? acme
        then "_cert"
        else invalid name "this generator has no certificate."
      else if generation.part == "issuerChainOf"
      then
        if g ? certificate
        then "_leaf"
        else invalid name "issuerChainOf requires a privately issued leaf."
      else if generation.part == "chainOf"
      then
        if ca && !generation.next
        then "_chain_unencrypted"
        else if leaf
        then "_cert"
        else invalid name "chainOf requires a current certificate."
      else if generation.part == "trustBundleOf"
      then
        if ca && !generation.next
        then "_trust_unencrypted"
        else invalid name "trustBundleOf requires a current private CA."
      else if ca
      then "_ca_key"
      else if leaf
      then "_cert_key"
      else "";
    key = stem + suffix;
    json = lib.hasSuffix ".json" (toString file);
    value = (lib.importJSON file).${key} or (invalid name "missing public field ${key} in ${toString file}. Generate it in the owning checkout.");
    material =
      removeAttrs source extras
      // {
        inherit generation;
        rotationKey = {
          inherit file public;
          inherit (generation) key next;
          history = !ca && !leaf && !generation.next;
          hasPublicKey = pair && !public;
          publicId = currentPrivate && generation.public;
          nixSigningKey = currentPrivate && g ? nixSigningKey;
          rotates = generation.rotate != null;
          password = generation.rotate != null && (g ? password || g ? random);
        };
      };
    # Keep a stable runtime identity across public-key changes so previousOf
    # retains the correct verifier key even though the bytes have changed.
    result =
      if generation.part == "issuerChainOf"
      then let
        authority = g.certificate.issuer;
        history = (lib.importJSON authority.file)."${authority.key}_pki_unencrypted";
      in
        material
        // {
          secrets.LEAF = idr-lib.secretFrom "${name}-leaf" {certificateOf = source.issuerChainOf;};
          template = "$LEAF\n" + lib.concatMapStrings (b: b.certificate) history.bridges;
        }
      else if public
      then
        if !json
        then invalid name "a public output requires a JSON SOPS file."
        else material // {template = value;}
      else
        material
        // {
          inherit key;
          sopsFile = file;
          format =
            if source.format != null || !(ca || leaf)
            then source.format
            else if json
            then "json"
            else "yaml";
        };
  in
    builtins.seq suffix (idr-lib.secretAt name result);
in {
  isRelation = value: lib.any (n: idr-lib.isSecret (value.${n} or null)) (lib.attrNames relations);
  options =
    relations
    // {
      generate = generator "Generate a persistent SOPS credential in the owning checkout.";
      lab = mkOption {
        type = types.submodule {
          options.generate = generator ''
            Generate the lab value in another way. By default it is generated
            as generate says. A generate.script is not run for it: without
            this option, write the lab value with sops. For a secret without
            generate, rotate is the schedule of the lab value.
          '';
        };
        default = {};
        description = "What differs for the value that lab machines read.";
      };
      rotate = mkOption {
        type = types.nullOr (types.submodule {options.interval = optional types.str "Rotation interval as a Nushell duration. Defaults to the SOPS annotation or generator interval.";});
        default = {};
        description = "Rotate generated keys when due. Set null to keep the initial key, even on a forced sweep.";
      };
      generation = mkOption {
        type = types.nullOr (lib.mkOptionType {
          name = "secretGeneration";
          check = lib.isAttrs;
          merge = lib.mergeEqualOption;
        });
        default = null;
        internal = true;
        description = "What an option of type secretSource resolved generate and rotate to.";
      };
    };
  secret = name: declared: let
    source = inLab declared;
  in
    if source.generate == null && (source.rotate == null || source.rotate.interval != null)
    then invalid name "set rotate on the generating declaration."
    else if source.generate != null || lib.any (k: source.${k} != null) (lib.attrNames relations)
    then resolve name source
    else idr-lib.secretAt name (removeAttrs source (extras ++ lib.optional (source.generation == null) "generation"));
}
