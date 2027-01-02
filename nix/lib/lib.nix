top @ {lib, ...}: let
  inputPaths = [
    ["buildInputs"]
    ["nativeBuildInputs"]
    ["propagatedBuildInputs"]
    ["propagatedNativeBuildInputs"]
    ["depsBuildBuild"]
    ["depsBuildTarget"]
    ["depsHostHost"]
    ["depsTargetTarget"]
    ["stdenv" "initialPath"]
    ["stdenv" "defaultBuildInputs"]
    ["stdenv" "defaultNativeBuildInputs"]
    ["initialPath"]
    ["defaultBuildInputs"]
    ["defaultNativeBuildInputs"]
  ];
  isLab = top.lab or false;
  # A lab file has a name that no production rule or glob matches, so the
  # tools of one flavour cannot re-encrypt the files of the other.
  labSibling = file: let
    base = baseNameOf file;
    parts = builtins.match "(.*)\\.enc\\.([^.]+)" base;
  in
    if builtins.match ".*\\.lab\\.[^.]+" base != null
    then file
    else if parts == null
    then null
    else dirOf file + "/${lib.elemAt parts 0}.lab.${lib.elemAt parts 1}";
  labFile = file: let
    sibling = labSibling file;
  in
    if !isLab
    then file
    else if sibling == null
    then throw "A lab machine reads <name>.lab.<extension> in place of <name>.enc.<extension>. ${toString file} has another name."
    else sibling;
  secretSourceWith = extra: inputType:
    lib.types.submodule ({name, ...}: let
      fields = {
        rotationKey = lib.mkOption {
          type = lib.types.nullOr (lib.mkOptionType {
            name = "rotationKey";
            check = lib.isAttrs;
            merge = lib.mergeEqualOption;
          });
          default = null;
          internal = true;
          description = "Owner file and field carrying the rotation reset identifier.";
        };
        key = lib.mkOption {
          description = ''
            SOPS secret key.
          '';
          type = lib.types.str;
          defaultText = "<name>";
          default = name;
        };
        sopsFile = lib.mkOption {
          description = ''
            SOPS file to read a secret from.

            If specified, then "exec"/"template"/"secrets" fields will be ignored,
              instead secret will be extracted from sops file using "key" field.
          '';
          type = lib.types.nullOr lib.types.path;
          default = null;
          apply = lib.mapNullable labFile;
        };
        format = lib.mkOption {
          description = ''
            Format of the SOPS file. When null, use sops-nix's configured format
            (YAML by default); sops-nix does not infer it from the file extension.
          '';
          type = lib.types.nullOr (lib.types.enum ["yaml" "json" "binary" "dotenv" "ini"]);
          default = null;
        };
        path = lib.mkOption {
          description = ''
            Runtime path of a SOPS secret, sops-nix's default when null. Without
            sopsFile, the secret is the file at this path, which the machine does
            not write: a file that an application keeps, or a public file in the
            Nix store, which a Nix path is copied to.
            Read the resolved path from config.idr.secrets.<name>.path.
          '';
          type = lib.types.nullOr (lib.types.coercedTo (lib.types.addCheck lib.types.path builtins.isPath) (path: "${path}") lib.types.str);
          default = null;
        };
        group = lib.mkOption {
          description = ''
            Existing group that reads the secret, which other secrets can share.
            When null, the machine creates a group for the secret.
          '';
          type = lib.types.nullOr lib.types.str;
          default = null;
        };
        restartUnits = lib.mkOption {
          description = "Additional systemd units for sops-nix to restart when this SOPS secret changes.";
          type = lib.types.listOf lib.types.str;
          default = [];
        };
        reloadUnits = lib.mkOption {
          description = "Additional systemd units for sops-nix to reload when this SOPS secret changes.";
          type = lib.types.listOf lib.types.str;
          default = [];
        };
        recipientMachines = lib.mkOption {
          description = ''
            Machines of other projects that read this SOPS file; they become
            recipients of it. Machines of the same project that use this source
            become recipients without being listed.
          '';
          type = lib.types.listOf lib.types.raw;
          default = [];
          example = lib.literalExpression "[ inputs.etcd.nixosConfigurations.etcd-1 ]";
        };
        exec = lib.mkOption {
          description = ''
            Shell code or an executable derivation to generate the secret. When
            null and no template is set, the secrets become a systemd
            EnvironmentFile.
          '';
          type = lib.types.nullOr (lib.types.coercedTo lib.types.package toString lib.types.str);
          default = null;
        };
        template = lib.mkOption {
          description = ''
            Template with variables, which will be processed via envsubst.

            If specified, takes precedence over exec script.
          '';
          type = lib.types.nullOr lib.types.str;
          default = null;
        };
        previousOf = lib.mkOption {
          description = ''
            Keep this secret's previous value for retainFor seconds after its
            bytes change. Before the first change and after expiry the file
            holds its current value.
          '';
          type = lib.types.nullOr inputType;
          default = null;
          visible = "shallow";
        };
        retainFor = lib.mkOption {
          description = "Seconds to keep the previous value from promotion in the owning project, or from local installation for machine-local history.";
          type = lib.types.ints.unsigned;
          default = 86400;
        };
        secrets = lib.mkOption {
          description = ''
            Inputs available to the exec script or template.
          '';
          type = lib.types.attrsOf inputType;
          default = {};
          # The documentation would otherwise recurse into nested sources.
          visible = "shallow";
        };
      };
    in {options = extra // fields;});
  # Export only the source features in use. A recipient of generated
  # material can request overlap without inheriting the issuance recipe.
  exportedSource = source:
    removeAttrs source (["generation"]
      ++ lib.optional ((source.rotationKey or null) == null) "rotationKey"
      ++ lib.optionals ((source.previousOf or null) == null) ["previousOf" "retainFor"]);
  # A secret as an option takes it: one that is resolved already stays as it
  # is, and a source becomes the secret of the name that `identityOf` gives
  # the option's location. So do several definitions that are not one and the
  # same secret: their sources are merged, as those of a source written in
  # parts are.
  secretWith = idr-lib: identityOf: let
    generator = import ./generation.nix {inherit lib idr-lib;};
    source = secretSourceWith generator.options (secretInput idr-lib);
  in
    lib.mkOptionType {
      name = "secret";
      description = "secret";
      descriptionClass = "noun";
      check = lib.isAttrs;
      merge = loc: defs: let
        values = map (def: def.value) defs;
        carried = lib.all (value: !(idr-lib.isSecret value) || value ? source) values;
        # The merged secret can be the only one of them that the machine
        # provides, as when several options take one source written in place
        # and a module gives them all to one option. So it keeps the recipe
        # of a secret that generates its own value, which the source for
        # another machine leaves out.
        sourceOf = secret:
          idr-lib.secretSourceOf secret
          // lib.optionalAttrs ((secret.generation.part or null) == "private" && !secret.generation.next) {inherit (secret) generation;};
      in
        if lib.length values == 1 && idr-lib.isSecret (lib.head values)
        then lib.head values
        else if lib.all idr-lib.isSecret values && (lib.all (value: value == lib.head values) (lib.tail values) || !carried)
        then lib.mergeEqualOption loc defs
        else
          generator.secret (identityOf loc) (source.merge loc (map (def:
            def
            // lib.optionalAttrs (idr-lib.isSecret def.value) {value = sourceOf def.value;})
          defs));
      inherit (source) getSubOptions;
    };
  # An input of a generated secret: a secret, or a source that its parent
  # names after itself and the input.
  secretInput = idr-lib: let
    source = secretSourceWith {} input;
    input =
      lib.types.either (lib.types.addCheck idr-lib.types.secret idr-lib.isSecret) source
      // {
        name = "secretInput";
        description = "secret or secret source";
        descriptionClass = "noun";
        inherit (source) getSubOptions;
      };
  in
    input;
  # The name of a secret that is a file of its own: its file's name, without
  # the hash of a store path, and a hash of its whole path.
  fileIdentity = withContext: let
    path = builtins.unsafeDiscardStringContext withContext;
    base = baseNameOf path;
    stored = builtins.match "[0-9a-z]{32}-(.+)" base;
    name =
      if stored == null
      then base
      else lib.head stored;
    word = lib.concatMapStrings (character:
      if builtins.match "[A-Za-z0-9_-]" character != null
      then character
      else "-") (lib.stringToCharacters (builtins.substring 0 32 name));
  in "file-${word}-${builtins.substring 0 8 (builtins.hashString "sha512" path)}";

  initialize = "idr-rotate-keys --initialize${lib.optionalString isLab " --lab"}";
  publicField = file: key:
    if !lib.hasSuffix ".json" (toString file)
    then throw "Reading ${key} during evaluation requires a JSON SOPS file."
    else if isLab && !builtins.pathExists file
    then throw "Missing lab file ${toString file}. Run ${initialize} in the owning project."
    else (lib.importJSON file).${key} or (throw "Missing public field ${key} in ${toString file}. Run ${initialize} in the owning project.");

  # A declaration in idr.secrets, rather than a SOPS file or its derivation.
  isDeclaration = value: lib.isAttrs value && !(value ? outPath);
  # One certificate from several mentions, each a declaration or its SOPS
  # file. They must name the same certificate and file; the declarations'
  # recipient machines add up. Machines are not deduplicated: comparing
  # their configurations would evaluate them.
  oneCertificate = what: values: let
    declarations = lib.filter isDeclaration values;
    # A lab machine reads the lab file of either.
    fileOf = value: let
      sibling = labSibling value;
    in
      toString (
        if isDeclaration value
        then value.sopsFile
        else if isLab && sibling != null
        then sibling
        else value
      );
  in
    if !(lib.all (value: fileOf value == fileOf (lib.head values)) values && lib.all (declaration: declaration.name == (lib.head declarations).name) declarations)
    then throw "${what} is given as different certificates."
    else if declarations == []
    then lib.head values
    else (lib.head declarations) // {recipientMachines = lib.concatMap (declaration: declaration.recipientMachines) declarations;};
in
  lib.fix (idr-lib: rec {
    /**
    Information about team. In the lab flavour, the `lab` table of a member
    replaces the fields that it names, as the keys of a machine's lab files
    replace the machine's.
    */
    team = let
      team_path = "${top.team}/team.toml";
      members =
        if builtins.pathExists team_path
        then builtins.fromTOML (builtins.readFile team_path)
        else {};
    in
      if isLab
      then lib.mapAttrs (_: member: member // (member.lab or {})) members
      else members;

    /**
    The lab flavour, in which machines read `<name>.lab.<extension>` in place
    of each SOPS file `<name>.enc.<extension>`. Anyone can decrypt a lab file,
    so a lab machine runs without access to the project's secrets.

    `enable`
    : Whether this evaluation is the lab flavour

    `file`
    : The file that this evaluation reads for a SOPS file

    `sibling`
    : The lab file of a SOPS file, or null when its name has none

    `infix`
    : The word before the extension of the SOPS files that this evaluation
      reads: `lab`, or `enc`

    `vm`
    : The name of a machine's local VM in this evaluation, also of its
      process, deploy node and SSH host: `lab-<machine>`, or `vm-<machine>`

    `networkPrefix`
    : The network of the lab VMs that belongs to a network of local VMs
      (`idr.qemu.networkPrefix`), so that a machine's two VMs have different
      addresses

    `age.recipient`, `age.identity`, `age.identitySecret`
    : The public age key that takes the place of every team member in a lab
      file's recipients: its recipient, its identity, and the identity as a
      secret

    `root.certificate`, `root.key`, `root.caCert`, `root.caKey`
    : The authority that issues a lab machine's certificates for
      `generate.acme`, which every lab machine trusts: its certificate and
      key, and the certificate as a PEM file in the store and the key as a
      secret, as `certificate` gives them for an authority

    All but `enable`, `file`, `sibling`, `infix`, `vm`, `networkPrefix` and `age.recipient` can only be read in the lab
    flavour: a machine that trusted this authority outside of it would trust
    everyone.
    */
    lab = let
      only = name: value:
        if isLab
        then value
        else throw "idr-lib.lab.${name} is public and only for lab machines. Read it where idr-lib.lab.enable holds.";
      keyFile = lib.splitString "\n" (builtins.readFile ./lab/age.txt);
      line = prefix: lib.removePrefix prefix (lib.findFirst (lib.hasPrefix prefix) (throw "nix/lib/lab/age.txt has no line that starts with ${prefix}") keyFile);
    in {
      enable = isLab;
      file = labFile;
      sibling = labSibling;
      networkPrefix = prefix: let
        hash = builtins.hashString "sha256" "idr-lab:${prefix}";
      in "fd${builtins.substring 0 2 hash}:${builtins.substring 2 4 hash}:${builtins.substring 6 4 hash}";
      vm = machine: "${
        if isLab
        then "lab"
        else "vm"
      }-${machine}";
      infix =
        if isLab
        then "lab"
        else "enc";
      # For the tools of either flavour, which hand these to lab commands.
      files = {
        age = ./lab/age.txt;
        rootCertificate = ./lab/root.crt;
        rootKey = ./lab/root.key;
      };
      age = {
        recipient = line "# public key: ";
        identity = only "age.identity" ("AGE-SECRET-KEY-" + line "AGE-SECRET-KEY-");
        identitySecret = only "age.identitySecret" (idr-lib.secretFrom "idr-lab-age-identity" {path = ./lab/age.txt;});
      };
      root = only "root" {
        certificate = builtins.readFile ./lab/root.crt;
        key = builtins.readFile ./lab/root.key;
        caCert = "${./lab/root.crt}";
        caKey = idr-lib.secretFrom "idr-lab-root-key" {path = ./lab/root.key;};
      };
    };

    /**
    Sandboxes for the serviceConfig of systemd services.
    */
    hardening = import ./hardening.nix {inherit lib;};

    /**
    Build a systemd socket and its forwarding service. Install both under
    the same unit name without a suffix. The listener and the forwarding
    command can run in different network namespaces, given as paths.

    Use protocol "tcp" for stream listeners (including Unix sockets) or
    "udp" for datagrams. The command receives the listening descriptors
    from systemd and must signal readiness for streams. Supply socket
    lifecycle dependencies in socket and service overrides in serviceConfig.
    */
    mkSocketProxy = {
      unit,
      description,
      listen,
      command,
      listenNamespace ? null,
      connectNamespace ? null,
      protocol ? "tcp",
      before ? [],
      socket ? {},
      serviceConfig ? {},
    }:
      assert lib.assertMsg (lib.elem protocol ["tcp" "udp"]) "mkSocketProxy expects tcp or udp."; let
        udp = protocol == "udp";
        # A deployment reloads and restarts running units before it starts new
        # ones, and their new configuration can need this socket.
        early = lib.optional (socket.enable or true) "sysinit-reactivation.target";
        place = path: lib.optionalAttrs (path != null) {NetworkNamespacePath = path;};
      in {
        socket = lib.recursiveUpdate socket {
          inherit description;
          # A namespace is an ordinary service. Waiting for it before
          # sockets.target would create a cycle through basic.target.
          unitConfig.DefaultDependencies = false;
          conflicts = ["shutdown.target"];
          before = ["shutdown.target"] ++ early ++ before ++ (socket.before or []);
          wantedBy = early ++ (socket.wantedBy or []);
          listenStreams = lib.optionals (!udp) listen;
          socketConfig =
            place listenNamespace
            // lib.optionalAttrs udp {
              ListenDatagram = listen;
              PassPacketInfo = true;
            };
        };
        service = {
          enable = socket.enable or true;
          inherit description;
          requires = ["${unit}.socket"];
          after = ["${unit}.socket"];
          # Retain the socket when the forwarding process changes.
          stopIfChanged = false;
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = idr-lib.hardening.service (place connectNamespace
            // {
              Type =
                if udp
                then "exec"
                else "notify";
              ExecStart = command;
              PrivateUsers = true;
              ProcSubset = "pid";
            }
            // serviceConfig);
        };
      };

    /**
    An IPv6 ULA /48 written as three full lowercase groups.
    */
    types.ulaPrefix = lib.types.strMatching "fd[0-9a-f]{2}(:[0-9a-f]{4}){2}";

    /**
    A TCP or UDP port from 1 through 65535, or an inclusive range
    written as `{ from = 50000; to = 60000; }`.
    */
    types.portOrRange = let
      port = lib.types.ints.between 1 65535;
    in
      lib.types.either port (lib.types.submodule {
        options = {
          from = lib.mkOption {
            type = port;
            description = "First port of the range.";
          };
          to = lib.mkOption {
            type = port;
            description = "Last port of the range.";
          };
        };
      });

    /**
    The transport protocol of a port, either `"tcp"` or `"udp"`.
    */
    types.transportProtocol = lib.types.enum ["tcp" "udp"];

    /**
    A TCP or UDP rule such as `{ proto = "tcp"; port = 443; }`.
    An inclusive port range must start at or below its upper bound.
    */
    types.portRule = lib.types.submodule {
      options = {
        proto = lib.mkOption {
          type = idr-lib.types.transportProtocol;
          description = "Transport protocol.";
        };
        port = lib.mkOption {
          type = lib.types.addCheck idr-lib.types.portOrRange (value: builtins.isInt value || value.from <= value.to);
          description = "Port number or inclusive port range.";
        };
      };
    };

    /**
    An IPv4 or IPv6 address without brackets or a prefix length.
    */
    types.ipAddress = lib.types.addCheck lib.types.str (value: idr-lib.isIPv4 value || idr-lib.isIPv6 value) // {description = "IPv4 or IPv6 address literal";};

    /**
    A bare IPv4 or IPv6 address accepted by `ip.isUnicast`.
    */
    types.unicastAddress = lib.types.addCheck lib.types.str idr-lib.ip.isUnicast // {description = "unicast IPv4 or IPv6 address";};

    /**
    The enabled entries of a named collection, without the enable flag.
    */
    enabledValues = entries:
      lib.concatMap (entry: lib.optional entry.enable (removeAttrs entry ["enable"])) (lib.attrValues entries);

    /**
    Name generated TCP and UDP grants by protocol and port or range.
    Identical grants share a name, for example `tcp-443` or `udp-5000-5099`.
    */
    portRules = rules:
      lib.listToAttrs (map (rule @ {
        proto,
        port,
      }: let
        number =
          if lib.isInt port
          then toString port
          else "${toString port.from}-${toString port.to}";
      in
        lib.nameValuePair "${proto}-${number}" rule)
      rules);

    /**
    Whether two selectors share a protocol and at least one port.
    Each takes `proto` and `port`, where `port` is a number or an inclusive
    range. Other fields such as source addresses are ignored.

    # Example

    ```nix
    portsOverlap {proto = "tcp"; port = 443;} {proto = "tcp"; port = {from = 440; to = 443;}}
    => true
    ```

    # Type

    ```
    portsOverlap :: AttrSet -> AttrSet -> Bool
    ```
    */
    portsOverlap = a: b:
      a.proto
      == b.proto
      && (a.port.from or a.port) <= (b.port.to or b.port)
      && (b.port.from or b.port) <= (a.port.to or a.port);

    /**
    All IPv4 and IPv6 networks, for example for the sources of a public listener.
    */
    allNetworks = ["0.0.0.0/0" "::/0"];

    /**
    Route selected traffic through an uplink and use its source address.
    A grant without destinations applies to both IP families.

    # Example

    ```nix
    uplinkRoutes {https = {proto = "tcp"; port = 443;};}
    ```

    # Type

    ```
    uplinkRoutes :: AttrSet -> AttrSet
    ```

    # Arguments

    grants
    : Traffic selectors for the uplink.
    */
    uplinkRoutes = lib.mapAttrs (_:
      lib.modules.mapDefinitionValue (grant:
        {
          destinations = lib.mkDefault allNetworks;
          masquerade = lib.mkDefault true;
        }
        // grant));

    /**
    Generate a deterministic IPv6 address using a prefix and some entropy text.

    # Example

    ```nix
    mkIPv6 "fd00:1234" "my-entropy"
    =>
    "fd00:1234:a0b1:861f:8e8f:6344:de5e:631a"
    ```

    # Type

    ```
    mkIPv6 :: String -> String -> String
    ```

    # Arguments

    prefix
    : An IPv6 prefix like "fd00:abcd"

    text
    : Textual entropy used to derive the address
    */
    mkIPv6 = prefix: text: let
      prefix_split = lib.splitString ":" prefix;
      prefix_split_len = builtins.length prefix_split;
      prefix_segments =
        lib.genList
        (i: let
          s = builtins.elemAt prefix_split i;
        in
          if s == "" || i == prefix_split_len - 1
          then s
          else lib.fixedWidthString 4 "0" s)
        prefix_split_len;
      hash = (lib.concatStringsSep "" prefix_segments) + builtins.hashString "sha256" text;
      segments = lib.genList (i: builtins.substring (i * 4) 4 hash) 8;
      normalizeSegment = segment: lib.toLower (lib.toHexString (lib.fromHexString segment));
    in
      lib.concatStringsSep ":" (builtins.map normalizeSegment segments);

    /**
    Like mkIPv6, but returns only specified amount of segments.

    # Example

    ```nix
    mkIPv6Segments "fd00:1234" 5 "my-entropy"
    =>
    "fd00:1234:a0b1:861f:8e8f"
    ```

    # Type

    ```
    mkIPv6Segments :: String -> Int -> String -> String
    ```

    # Arguments

    prefix
    : An IPv6 prefix like "fd00:abcd"

    total_segments
    : Number of segments (max = 8)

    text
    : Textual entropy used to derive the address
    */
    mkIPv6Segments = prefix: total_segments: text: let
      ip = mkIPv6 prefix text;
      segments = lib.take total_segments (lib.splitString ":" ip);
    in
      lib.concatStringsSep ":" segments;

    /**
    # Type


        types.secret :: OptionType


    The type of an option that takes a secret: a declared one, such as
    `config.idr.secrets.<name>`, or a source written in its place, as in
    `idr.secrets.<name>`, which gets a name from the option's location, or
    from its path if it is a file of its own. The value has the secret's
    `path`, `group`, `reloadTarget` and `restartTarget`. The module lists it
    in `idr.secrets-used`, so that the machine provides it.
    */
    types.secret = secretWith idr-lib (loc: let
      # A specialisation is the same machine: a secret keeps its name when
      # the machine switches to one.
      machine = rest:
        if rest == []
        then []
        else if lib.length rest >= 3 && lib.head rest == "specialisation" && lib.elemAt rest 2 == "configuration"
        then machine (lib.drop 3 rest)
        else [(lib.head rest)] ++ machine (lib.tail rest);
      place = machine loc;
      # The modular service that the option belongs to, as its unit is named.
      nested = names: rest:
        if lib.length rest >= 2 && lib.head rest == "services"
        then nested (names ++ [(lib.elemAt rest 1)]) (lib.drop 2 rest)
        else lib.concatStringsSep "-" (lib.filter (name: name != "") names);
      service = rest:
        if lib.length rest < 3
        then ""
        else if lib.take 2 rest == ["system" "services"]
        then nested [(lib.elemAt rest 2)] (lib.drop 3 rest)
        else service (lib.tail rest);
      owner = service place;
      words = lib.filter (word: builtins.match "[A-Za-z0-9_-]+" word != null) (lib.takeEnd 2 place);
    in "${lib.optionalString (owner != "") "svc-${owner}--"}${lib.concatStringsSep "-" words}-${idr-lib.shortHash 8 (lib.concatStringsSep "." place)}");

    /**
    # Type


        types.sharedSecret :: OptionType


    As `types.secret`, for a secret that belongs to a service on another
    machine: a declared one gets a name from the option's location too, so
    that it cannot meet a secret of this machine under the name that it has
    there.
    */
    types.sharedSecret =
      lib.types.coercedTo (lib.types.addCheck idr-lib.types.secret (value: idr-lib.isSecret value && value ? source)) idr-lib.secretSourceOf idr-lib.types.secret
      // {inherit (idr-lib.types.secret) name description descriptionClass;};

    /**
    The type of `idr.secrets.<name>`: a secret named by its attribute, which
    `identityOf` turns into the name the machine provides it under.
    */
    types.secretNamed = identityOf: secretWith idr-lib (loc: identityOf (lib.last loc));

    /**
    The secret that a source provides under a name: where its file is at
    runtime, the group that reads it, and the targets that follow its
    changes. The source stays with it, as `source`, so that a machine that
    uses the secret can provide it. A file of its own is named after its
    path instead, so that all uses of one file share a secret and a group.
    */
    secretAt = given: source: let
      file = idr-lib.isFileSource source;
      identity =
        if file
        then fileIdentity source.path
        else given;
      resolve = variable: input:
        if idr-lib.isSecret input
        then input
        else idr-lib.secretAt "${identity}-${variable}" input;
    in
      {
        path =
          if file
          then source.path
          else if source.sopsFile == null
          then "/run/idr-secrets/${identity}"
          else if source.path != null
          then source.path
          else "/run/secrets/${identity}";
        group =
          if source.group != null
          then source.group
          else idr-lib.secretGroup identity;
        reloadTarget = "op-key-${identity}-reload.target";
        restartTarget = "op-key-${identity}-restart.target";
        source =
          source
          // {
            inherit identity;
            secrets = lib.mapAttrs resolve source.secrets;
            previousOf = lib.mapNullable (resolve "current") (source.previousOf or null);
          };
      }
      // lib.optionalAttrs (source.rotationKey.hasPublicKey or false) {
        publicKey = publicField source.sopsFile "${source.key}_pub_unencrypted";
      }
      // lib.optionalAttrs (source.rotationKey.nixSigningKey or false) {
        publicKeys = publicField source.sopsFile "${source.key}_trust_unencrypted";
      }
      // lib.optionalAttrs (source ? generation) (let
        inherit (source) generation;
        inherit (generation) generate;
        ca = generate ? ca;
        public = suffix: publicField source.sopsFile "${name}_${suffix}_unencrypted";
        pem = part: builtins.toFile (lib.strings.sanitizeDerivationName "${name}-${part}.pem") (public part);
        name = generation.key + lib.optionalString generation.next "_next";
      in
        {
          inherit generation;
        }
        // lib.optionalAttrs ((ca || generate ? acme || generate ? certificate) && generation.part == "private") {
          certificate =
            (idr-lib.certificate {
              inherit name ca;
              inherit (source) sopsFile recipientMachines rotationKey;
            })
            // {
              inherit name ca;
              inherit (source) sopsFile recipientMachines;
              domains = generate.certificate.subjectAltNames.dns or (generate.ca or generate.acme).domains;
            }
            // lib.optionalAttrs (ca && !generation.next) {
              isRoot = generate.ca.issuer == null;
              caChain = pem "chain";
              caBundle = pem "trust";
            };
        });

    # A consuming machine can request published history or advance credentials
    # without receiving the recipe for issuing them.
    secretGenerationRequests = source: let
      parent = source.previousOf.source.rotationKey or null;
    in
      lib.optional (source ? generation) source.generation
      ++ lib.optional (!(source ? generation) && (source.rotationKey.next or false)) source.rotationKey
      ++ lib.optional ((parent.history or false) && source.retainFor > 0) {
        inherit (parent) file key public;
        inherit (source) retainFor;
        next = false;
      };

    # Multiple verifiers can consume a generated password in any deploy
    # order while the previous password covers the last client's switch.
    rotatingPassword = secret:
      (secret.source.rotationKey.password or false) && !secret.source.rotationKey.next;
    passwordOverlap = idr-lib.passwordOverlapFor 172800;
    passwordOverlapFor = retainFor: secret: let
      inherit (secret.source) identity sopsFile format rotationKey;
    in
      [secret]
      ++ lib.optionals (idr-lib.rotatingPassword secret) [
        (idr-lib.secretFrom "${identity}-next" {
          inherit sopsFile format;
          key = "${rotationKey.key}_next";
          rotationKey =
            rotationKey
            // {
              next = true;
              history = false;
            };
        })
        (idr-lib.secretFrom "${identity}-previous${lib.optionalString (retainFor != 172800) "-${toString retainFor}"}" {
          previousOf = secret;
          inherit retainFor;
        })
      ];

    # Separate user names let Envoy accept overlapping generations at once.
    passwordUser = pkgs: password: {
      secrets.PASSWORD = password;
      exec = pkgs.writers.writeNu "idr-password-user" ''
        $"idr-($env.PASSWORD | str trim --right --char "\n" | hash sha256 | str substring 0..15)"
      '';
    };

    passwordUsers = pkgs: identity: passwords: let
      accepted = index: password:
        if password.rotationKey.password or false
        then idr-lib.passwordOverlap (idr-lib.secretFrom "${identity}-${toString index}" password)
        else [password];
      values = lib.concatLists (lib.imap0 accepted passwords);
    in {
      secrets = lib.listToAttrs (lib.imap0 (index: password: lib.nameValuePair "PASSWORD_${toString index}" password) values);
      exec = pkgs.writers.writeNu "idr-password-users" ''
        $env | transpose name value | where name =~ '^PASSWORD_[0-9]+$' | each {|entry|
          let password = $entry.value | str trim --right --char "\n"
          $"idr-($password | hash sha256 | str substring 0..15):{SHA}($password | ^${lib.getExe' pkgs.coreutils "sha1sum"} | split row " " | first | decode hex | encode base64)"
        } | uniq | str join "\n"
      '';
    };

    # A reloading client needs to read both parts from a single generation.
    loginCredentials = pkgs: identity: user: password:
      idr-lib.secretFrom identity {
        secrets.PASSWORD = password;
        exec = pkgs.writers.writeNu "idr-login" ''
          {user: ${builtins.toJSON user}, password: $env.PASSWORD} | to json --raw
        '';
      };

    loginRotationOption = lib.mkOption {
      type = lib.types.nullOr (lib.types.submodule {
        options = {
          names = lib.mkOption {
            type = lib.types.addCheck (lib.types.listOf lib.types.nonEmptyStr) (ns: lib.length ns == 3 && lib.allUnique ns);
            description = "Three distinct login names reserved for this client. The first is used at enrollment.";
          };
          retainFor = lib.mkOption {
            type = lib.types.ints.positive;
            default = 172800;
            description = "Seconds to retain the outgoing login from promotion. Include rollout time and the lifetime of outstanding requests.";
          };
        };
      });
      default = null;
      description = "Rotate a generated credential together with its public login. Deploy the prepared login everywhere before the first promotion. Null keeps manual login selection.";
    };

    # The public counter advances with promotion, never on a metadata edit or
    # expiry. Each deployment selects the same login for the same password.
    rotatingLogin = rotation: secret: let
      inherit (secret.source.rotationKey) key file;
      doc =
        if builtins.pathExists file
        then lib.importJSON file
        else {};
      stamp = doc."${key}_generation_unencrypted" or {};
      generation = stamp.generation or 0;
      at = doc."${key}_previous_at_unencrypted" or 0;
      start = stamp.loginBase or generation;
      slot = offset: lib.elemAt rotation.names (lib.mod (generation - start + offset) 3);
      parts = idr-lib.passwordOverlapFor rotation.retainFor secret;
      prepared = lib.elemAt parts 1;
    in
      assert lib.assertMsg (idr-lib.rotatingPassword secret) "Login rotation requires a rotating generate.random or generate.password secret.";
      assert lib.assertMsg (lib.hasSuffix ".${idr-lib.lab.infix}.json" (toString file)) "Rotating logins read the public generation from a JSON SOPS file."; rec {
        inherit generation;
        user = slot 0;
        nextUser = slot 1;
        previousUser = slot 2;
        current = secret;
        next =
          prepared
          // {
            source =
              prepared.source
              // {
                rotationKey = prepared.source.rotationKey // {login = true;};
              };
          };
        previous = lib.elemAt parts 2;
        expires =
          if at == 0 || generation == start
          then 0
          else at + lib.min rotation.retainFor (stamp.retainFor or rotation.retainFor);
        passwords = {
          ${user} = current;
          ${nextUser} = next;
          ${previousUser} = previous;
        };
      };

    blockSecretRotation = reason: secrets: {options, ...}: {
      config = lib.optionalAttrs (options ? idr.secrets-rotation-blocked) {
        idr.secrets-rotation-blocked = map (secret: {inherit secret reason;}) (lib.filter lib.isAttrs secrets);
      };
    };

    /**
    Command for a unit of root that tells the followers of secrets that a
    program has written anew: it reloads their reload targets and restarts the
    units listed for their restart targets in `idr.secrets-restarts` that began
    to start before.

    # Arguments

    pkgs
    : Packages for the machine

    name
    : The unit's name

    secrets
    : The secrets that the program writes

    restarted
    : The machine's `config.idr.secrets-restarted`
    */
    tellSecretFollowers = pkgs: {
      name,
      secrets,
      restarted,
    }: "${pkgs.writers.writeNu "idr-secrets-renewed" (builtins.readFile ../secrets/renewed.nu)} ${pkgs.writers.writeJSON "${name}.json" {
      files = map (secret: secret.path) secrets;
      reload = map (secret: secret.reloadTarget) secrets;
      restart = lib.unique (lib.concatMap (secret: restarted.${secret.restartTarget} or []) secrets);
    }}";

    /**
    What a service that issues certificates or tokens with the key of an
    authority of `idr.secrets` lists in its `idr.secrets-issuer-retention`:
    verifiers then trust a replaced authority for as long as what the service
    issued with it can be in use. Empty for a key that `idr-update-certs`
    does not keep.

    # Arguments

    key
    : The authority's key, as a secret

    seconds
    : The longest life of what the service issues
    */
    issuerRetention = key: seconds: let
      kept = key.source.rotationKey or null;
    in
      lib.optional (kept != null) {
        inherit (kept) file key;
        # The last machine can issue until its deployment, a day by default,
        # and two days cover delays of the deployment.
        seconds = seconds + 3 * 86400;
      };

    /**
    Whether a source is a file of its own, which the machine does not write:
    one with a path but no SOPS file. Deciding it does not evaluate a
    generator, which may read other options.
    */
    isFileSource = source: source.path != null && source.sopsFile == null;

    /**
    A secret's group, as systemd-sysusers allows: of letters, digits, `_` and
    `-`, within 31 characters. Another name is shortened, with the rest
    written as `_`, and keeps a hash of the whole.
    */
    secretGroup = name: let
      group = "keys_${name}";
      allowed = character: builtins.match "[A-Za-z0-9_-]" character != null;
      shortened = lib.concatMapStrings (character:
        if allowed character
        then character
        else "_") (lib.stringToCharacters (builtins.substring 0 17 name));
    in
      if lib.stringLength group <= 31 && lib.all allowed (lib.stringToCharacters name)
      then group
      else "keys_${shortened}-${idr-lib.shortHash 8 name}";

    /**
    # Type


        types.secretSource :: OptionType


    How a secret is derived, as in `idr.secrets.<name>`: a key in a SOPS
    file, a previous value, or a file generated from other sources. Each
    input is itself a source, so another machine can resolve the same tree.
    Takes what `types.secret` takes. A secret written in place may have no
    other declaration, so its source keeps what `generate` asks for.
    */
    types.secretSource = lib.mkOptionType {
      name = "secretSource";
      description = "secret source";
      descriptionClass = "noun";
      inherit (idr-lib.types.secret) check getSubOptions;
      merge = loc: defs: let
        secret = idr-lib.types.secret.merge loc defs;
        declared = lib.any (def: idr-lib.isSecret def.value) defs;
        generation = secret.generation or null;
      in
        idr-lib.secretSourceOf secret
        // lib.optionalAttrs (!declared && generation != null && generation.part == "private" && !generation.next) {inherit generation;};
    };

    /**
    The source that a secret was made from, for another machine to provide
    it under a name of its own. A secret that only names a file has none.
    */
    secretSourceOf = secret:
      exportedSource (
        removeAttrs (secret.source or (throw "Another machine cannot provide the secret at ${secret.path}, which has no source.")) ["identity"]
        // {
          secrets = lib.mapAttrs (_: idr-lib.secretSourceOf) secret.source.secrets;
          previousOf = lib.mapNullable idr-lib.secretSourceOf (secret.source.previousOf or null);
        }
      );

    /**
    The inputs a machine reads to provide a secret, whether resolved or
    still declared as sources for another machine.
    */
    secretInputs = source:
      if (source.sopsFile or null) != null
      then []
      else if (source.previousOf or null) != null
      then [source.previousOf]
      else lib.attrValues (source.secrets or {});

    /**
    The SOPS files of secrets or sources given to another machine, including
    their inputs. Leave recipient machines unevaluated.
    */
    secretSopsFiles = values:
      lib.concatMap (value: let
        source = value.source or value;
      in
        if (source.sopsFile or null) != null
        then [
          {
            file = source.sopsFile;
            recipientMachines = source.recipientMachines or [];
          }
        ]
        else idr-lib.secretSopsFiles (idr-lib.secretInputs source))
      values;

    /**
    # Type


        types.atLeast :: Int -> OptionType


    An integer no smaller than the given minimum, for a value that has a
    lower bound but no upper one.
    */
    types.atLeast = minimum: lib.types.addCheck lib.types.int (n: n >= minimum) // {description = "integer of at least ${toString minimum}";};

    /**
    # Type


        types.jsonMergedBy :: { key :: [String] -> String | [[String]] | Null, unique :: [String] -> Bool, atomTypes :: [OptionType], description :: String } -> { json :: OptionType, jsonList :: OptionType }


    Types for a program's own configuration format, given as JSON values:
    `json` for any value and `jsonList` for its lists. `key` tells, by a
    list's location, the field that identifies its elements, a list of
    fields that together identify them, or null. In a list with such a field
    or fields, elements with the same values merge, in the order in which the
    values first appear, and elements without one stay as they are. Other
    lists concatenate; those that `unique` names keep equal elements once.
    Elements may be wrapped in mkIf, mkMerge or a priority, as definitions.
    `atomTypes` can add types checked before objects, such as secret references
    that merge as a whole.
    */
    types.jsonMergedBy = {
      key,
      unique ? (_: false),
      atomTypes ? [],
      description ? "list of JSON values",
    }: let
      json =
        lib.types.nullOr (lib.types.oneOf (
          [lib.types.bool lib.types.int lib.types.float lib.types.str lib.types.path]
          ++ atomTypes
          ++ [(lib.types.attrsOf json) jsonList]
        ))
        // {description = "JSON value";};
      jsonList = lib.types.mkOptionType {
        name = "jsonList";
        inherit description;
        descriptionClass = "noun";
        check = lib.isList;
        merge = loc: defs: let
          identity = key loc;
          # The elements behind mkMerge, true mkIf and mkOrder, as definitions
          # would be, keeping priorities. Keys, not orders, place merged
          # elements.
          discharge = value:
            if value._type or null == "merge"
            then lib.concatMap discharge value.contents
            else if value._type or null == "if"
            then lib.optionals value.condition (discharge value.content)
            else if value._type or null == "order"
            then discharge value.content
            else if value._type or null == "override"
            then map (content: value // {inherit content;}) (discharge value.content)
            else [value];
          # A value as the module system resolves it, or null when it has none.
          plain = value:
            (lib.modules.mergeDefinitions loc lib.types.raw [
              {
                file = "<${
                  if lib.isString identity
                  then identity
                  else builtins.toJSON identity
                }>";
                inherit value;
              }
            ])
            .optionalValue
            .value
            or null;
          entries = lib.concatMap (def:
            lib.concatMap (element:
              map (value: {
                inherit (def) file;
                inherit value;
              }) (discharge element))
            def.value)
          defs;
          identityOf = entry: let
            value =
              if entry.value._type or null == "override"
              then entry.value.content
              else entry.value;
            paths =
              if lib.isString identity
              then [[identity]]
              else if lib.isList identity
              then identity
              else [];
            # Read through wrappers at every step, as a priority may wrap a
            # field or the object that holds it.
            read = path: value: let
              resolved = plain value;
            in
              if path == []
              then resolved
              else if lib.isAttrs resolved && builtins.hasAttr (lib.head path) resolved
              then read (lib.tail path) resolved.${lib.head path}
              else null;
            values = map (path: read path value) paths;
          in
            if
              lib.isAttrs value
              && paths != []
              && lib.all lib.isString values
              && (lib.length values > 1 || lib.head values != "")
            then
              if lib.length values == 1
              then lib.head values
              else values
            else null;
          # An element's identity, or, without one, its position.
          keyed =
            lib.imap0 (position: entry: let
              name = identityOf entry;
            in {
              inherit entry;
              key =
                if (lib.isString name && name != "") || lib.isList name
                then {inherit name;}
                else {inherit position;};
            })
            entries;
          concatenated = (lib.types.listOf json).merge loc defs;
        in
          if identity != null
          then
            map (key:
              json.merge (loc
                ++ [
                  "[${
                    if key ? name
                    then
                      if lib.isString key.name
                      then key.name
                      else builtins.toJSON key.name
                    else "#${toString key.position}"
                  }]"
                ])
              (lib.modules.filterOverrides (map (keyed: keyed.entry) (lib.filter (keyed: keyed.key == key) keyed))))
            (lib.unique (map (keyed: keyed.key) keyed))
          else if unique loc
          then lib.unique concatenated
          else concatenated;
      };
    in {
      inherit json jsonList;
    };

    /**
    Import all `flake-module.nix` files from subdirectories in a given folder.

    # Example

    ```nix
    importFlakeModules ./modules {}
    ```

    # Type

    ```
    importFlakeModules :: Path -> AttrSet -> AttrSet
    ```

    # Arguments

    directory
    : A directory whose subfolders may contain `flake-module.nix`

    args
    : The arguments passed to each module
    */
    importFlakeModules = directory: args: let
      # A project whose flake.nix takes this function from the inputs of its
      # outputs calls the production library in its lab flavour too.
      flavoured =
        if (args.idr-lab or false) && !isLab
        then import ./lib.nix (top // {lab = true;})
        else idr-lib;
      args' = args // {idr-lib = flavoured;};
    in
      lib.concatMapAttrs (name: _: let
        modulePath = directory + "/${name}/flake-module.nix";
      in
        lib.optionalAttrs (lib.pathIsRegularFile modulePath) {
          "${name}" = lib.modules.importApply modulePath args';
        })
      (builtins.readDir directory);

    /**
    Import `.nix` files directly inside a directory using `importApplyAll`.
    Each file takes the supplied arguments and returns a module.

    # Example

    ```nix
    imports = importModules ./config top;
    ```

    # Type

    ```
    importModules :: Path -> AttrSet -> [Module]
    ```

    # Arguments

    directory
    : A directory containing module files

    args
    : The arguments passed to each module
    */
    importModules = directory: args:
      importApplyAll args (
        lib.mapAttrsToList (name: _: directory + "/${name}") (
          lib.filterAttrs (name: _: lib.hasSuffix ".nix" name && lib.pathIsRegularFile (directory + "/${name}"))
          (builtins.readDir directory)
        )
      );

    /**
    Import a list of module files with the supplied arguments.

    # Example

    ```nix
    importApplyAll {} [./module-a.nix ./module-b.nix]
    ```

    # Type

    ```
    importApplyAll :: AttrSet -> [Path] -> [Module]
    ```

    # Arguments

    args
    : The arguments passed to each module

    modules
    : Module file paths
    */
    importApplyAll = args: modules: builtins.map (module: lib.modules.importApply module args) modules;

    /**
    Collect all non-self recursive flake inputs into a flat list, with one
    entry per source path.

    # Type

    ```
    collectFlakeInputs :: AttrSet -> List AttrSet
    ```

    # Arguments

    inputs
    : The flake inputs
    */
    collectFlakeInputs = inputs: let
      go = result: input: (
        if builtins.elem input result
        then []
        else ([input] ++ lib.concatMap (go (result ++ [input])) (builtins.attrValues (input.inputs or {})))
      );
      # Traverse before deduplicating: the same source can be instantiated with
      # different input overrides, whose dependencies must all remain available.
      allInputs = lib.concatMap (go []) (lib.attrValues (builtins.removeAttrs inputs ["self"]));
      collected =
        lib.foldl' (acc: input: let
          # Hash lazy-tree paths before using them as attribute keys.
          key = builtins.unsafeDiscardStringContext (builtins.hashString "sha256" (toString input));
        in
          if acc.seen ? ${key}
          then acc
          else {
            seen = acc.seen // {${key} = true;};
            result = acc.result ++ [input];
          }) {
          seen = {};
          result = [];
        }
        allInputs;
    in
      collected.result;

    /**
    Generate a deterministic local IPv6 address using a preset prefix.
    Can be used in conjuction with idr.preset.loopback.addresses for internal communication.
    For example, application will listen on local IPv6 address, and traefik will communicate with application using that address.

    # Type

    ```
    mkLocalIPv6 :: String -> String
    ```

    # Arguments

    text
    : Entropy text used to derive the IPv6 address
    */
    mkLocalIPv6 = mkIPv6 "fdcd:2227:0b15";

    /**
    IPv4 and IPv6 operations. `normalized address` gives a consistent
    spelling for comparison. `isUnicast address` accepts host addresses
    for private or public interfaces, excluding loopback, link-local,
    unspecified, multicast and IPv4-mapped IPv6 addresses.

    `isNetwork value` accepts a bare address or a CIDR with zero host bits.
    `contains outer inner` checks whether all of inner lies in outer.
    `bounds value` returns the inclusive `first` and `last` addresses.
    A bare address represents a single host in both operations.
    */
    ip = import ./ip.nix {inherit lib isIPv4;};

    /**
    Check whether a string is an IPv6 address without a prefix length.

    # Type

    ```
    isIPv6 :: String -> Bool
    ```

    # Arguments

    ip
    : A string potentially representing an IPv6 address
    */
    isIPv6 = ip:
      lib.hasInfix ":" ip && (builtins.tryEval (idr-lib.ip.normalized ip)).success;

    /**
    Check whether a string is an IPv4 address in dotted-decimal form,
    without a prefix length.

    # Type

    ```
    isIPv4 :: String -> Bool
    ```

    # Arguments

    ip
    : A string potentially representing an IPv4 address
    */
    isIPv4 = ip: let
      octet = "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
    in
      builtins.match "${octet}\\.${octet}\\.${octet}\\.${octet}" ip != null;

    /**
    Extract a lowercase DNS name and port from an HTTP or HTTPS URL.
    For example, `https://Cache.Example.org./store` gives
    `cache.example.org:443`. Return null for IP literals, other schemes
    and non-string inputs. This extracts the endpoint without validating
    the URL.
    */
    httpHostPort = url: let
      parts = builtins.match "(https?)://([^/?#@]*@)?([A-Za-z0-9.-]+)(:([0-9]+))?([/?#].*)?" url;
      host = lib.toLower (lib.removeSuffix "." (lib.elemAt parts 2));
      port =
        if lib.elemAt parts 4 != null
        then lib.elemAt parts 4
        else if lib.elemAt parts 0 == "https"
        then "443"
        else "80";
    in
      if !(lib.isString url) || parts == null || builtins.match "[0-9.]+" host != null
      then null
      else "${host}:${port}";

    /**
    Check a DNS name or `host:port` against the mesh suffix and the
    exact and wildcard names of the supplied peers. A null endpoint
    yields null, so callers can select external endpoints with `== false`.
    */
    mesh.inMesh = peers: endpoint:
      if endpoint == null
      then null
      else let
        host = lib.head (lib.splitString ":" endpoint);
        matches = name: name == host || (lib.hasPrefix "*." name && lib.hasSuffix (lib.removePrefix "*" name) host);
      in
        lib.hasSuffix ".mesh" host || lib.any (peer: lib.any matches peer.names) (lib.attrValues peers);

    /**
    The address at which a client on the same host reaches a server that
    listens on the given host: loopback for a wildcard, the address itself
    for an IP literal, and null for a host name, which only the machine
    resolves.

    # Type

    ```
    listenerAddress :: String -> String | Null
    ```

    # Arguments

    host
    : The host that the server listens on, IPv6 without brackets
    */
    listenerAddress = host:
      if host == "::"
      then "::1"
      else if host == "0.0.0.0"
      then "127.0.0.1"
      else if idr-lib.isIPv4 host || idr-lib.isIPv6 host
      then host
      else null;

    /**
    Like mkLocalIPv6, but uses podman's default network as prefix.

    # Type

    ```
    mkContainerIPv6 :: String -> String
    ```

    # Arguments

    text
    : Entropy text used to derive the IPv6 address
    */
    mkContainerIPv6 = mkIPv6 "fda8:35f4:8bb1";

    /**
    Extract all unique derivation inputs from a set of derivations.
    Useful to add all dependencies to dev shell.

    # Type

    ```
    inputsFrom :: [Derivation] -> [Derivation]
    ```

    # Arguments

    inputsFrom
    : List of derivations from which to collect inputs
    */
    inputsFrom = packages: let
      getInputs = pkg:
        lib.concatMap (path: lib.attrByPath path [] pkg) inputPaths;
    in
      lib.unique (
        builtins.filter lib.isDerivation (
          lib.concatMap getInputs packages
        )
      );

    transitiveInputsFrom = seed: let
      go = current: let
        currentSet = builtins.listToAttrs (
          map (x: {
            name = builtins.unsafeDiscardStringContext x.outPath;
            value = true;
          })
          current
        );
        new = builtins.filter (x: !(currentSet ? ${builtins.unsafeDiscardStringContext x.outPath})) (inputsFrom current);
      in
        if new == []
        then current
        else go (current ++ new);
    in
      go seed;

    /**
    Format an host for URL usage, wrapping IPv6 addresses in square brackets.

    This is useful when constructing URLs with literal IPs, as IPv6 must be enclosed
    in brackets (e.g., `[::1]:8080`) to be valid in URI form. IPv4 addresses and domains are returned unchanged.

    # Example

        normalizeHost "192.168.1.1"
        => "192.168.1.1"

        normalizeHost "fd00::1"
        => "[fd00::1]"

    # Type

        normalizeHost :: String -> String

    # Arguments

    ip
    : A string representing an IPv4 or IPv6 address
    */
    normalizeHost = host:
      if lib.hasInfix ":" host && !(lib.hasPrefix "[" host)
      then "[${host}]"
      else host;

    /**
    Evaluate the same cluster declaration as a Kubernetes state publisher.
    Use `manifests` for public objects and `command` for a complete apply.

    # Arguments

    pkgs
    : Packages for the machine that runs the command

    declaration
    : The Kubernetes state settings as a module
    */
    kubernetesState = pkgs: declaration:
      (lib.evalModules {
        modules = [(import ../kubernetes-state/declaration.nix {inherit idr-lib pkgs;}) declaration];
      }).config;

    /**
    A secret in place of a value in settings that are otherwise free-form:
    one that is resolved already, or a source that `sopsFile`, `previousOf`
    or a relation to a generated credential distinguishes from the settings around it. A module lists those it
    finds in `idr.secrets-used`.
    */
    types.settingsSecret = let
      inherit (import ./generation.nix {inherit lib idr-lib;}) isRelation;
    in
      lib.types.addCheck idr-lib.types.secret (value: idr-lib.isSecret value || (builtins.isAttrs value && (value ? sopsFile || builtins.isAttrs (value.previousOf or null) || isRelation value)));

    /**
    Check whether a value is a resolved secret: one with the fields that tell
    where its file is and what follows its changes.

    # Type

        isSecret :: Any -> Bool

    # Arguments

    value
    : The value to check
    */
    isSecret = value:
      builtins.isAttrs value
      && lib.all (field: value ? ${field}) ["group" "path" "reloadTarget" "restartTarget"];

    /**
    Replace each secret in settings that are otherwise free-form by what a
    function makes of it. Attributes that are null are left out.

    # Type

        mapSettingsSecrets :: (Secret -> Any) -> Any -> Any

    # Arguments

    replace
    : What stands in place of a secret

    settings
    : The settings, with secrets as `types.settingsSecret` takes them
    */
    mapSettingsSecrets = replace: settings: let
      walk = value:
        if idr-lib.isSecret value
        then replace value
        else if lib.isAttrs value && !(value ? outPath)
        then lib.mapAttrs (_: walk) (lib.filterAttrs (_: inner: inner != null) value)
        else if lib.isList value
        then map walk value
        else value;
    in
      walk settings;

    /**
    What a module needs in order to give an application its settings as one
    JSON file, which is also YAML, when the settings hold secrets. The file
    is written when the service starts, from a template in the store and the
    secrets as the unit's credentials, so no secret enters the store.

    # Type

        secretSettings :: { pkgs :: Pkgs, name :: String, settings :: Any } -> {
          secrets :: [Secret],
          restartTargets :: [String],
          credentials :: [String],
          render :: String -> String,
          placeholders :: Path
        }

    # Arguments

    pkgs
    : The package set that the service runs with

    name
    : A name for the files in the store

    settings
    : The settings, with secrets as `types.settingsSecret` takes them

    # Result

    secrets
    : The secrets found, for `idr.secrets-used`

    restartTargets
    : Their restart targets, for `idr.secrets-restarts`

    credentials
    : The unit's `LoadCredential` entries

    render
    : The command, for `ExecStartPre`, that writes the settings with their
      secrets to the given file

    placeholders
    : The settings with the text `secret` in place of each secret, for a
      check when the service is built
    */
    secretSettings = {
      pkgs,
      name,
      settings,
    }: let
      found = value:
        if idr-lib.isSecret value
        then [value]
        else if lib.isAttrs value && !(value ? outPath)
        then lib.concatMap found (lib.attrValues value)
        else if lib.isList value
        then lib.concatMap found value
        else [];
      secrets = lib.unique (found settings);
      credential = secret: "settings-${builtins.substring 0 16 (builtins.hashString "sha256" (toString secret.path))}";
      # A secret is a JSON object with this one field, which names its credential.
      template = pkgs.writeText "${name}-template.json" (builtins.toJSON (idr-lib.mapSettingsSecrets (secret: {"@idr-secret@" = credential secret;}) settings));
      program = pkgs.writers.writeNu "idr-render-settings" (builtins.readFile ./render-settings.nu);
    in {
      inherit secrets;
      restartTargets = lib.unique (map (secret: secret.restartTarget) secrets);
      credentials = map (secret: "${credential secret}:${toString secret.path}") secrets;
      render = output: "${program} ${template} ${output}";
      placeholders = pkgs.writeText "${name}-placeholders.json" (builtins.toJSON (idr-lib.mapSettingsSecrets (_: "secret") settings));
    };

    /**
    The command, for a unit's `ExecStartPost`, that waits until the service
    answers an HTTP request, and fails as soon as its main process has gone:
    a start that fails then ends at once.

    # Type

        waitForHttp :: Pkgs -> String -> String -> String

    # Arguments

    pkgs
    : The package set that the service runs with

    name
    : The application's name, for the message when it stops

    url
    : The address to request, which answers with success once the service is ready
    */
    waitForHttp = pkgs: name: url: "${pkgs.writers.writeNu "idr-wait-for-http" (builtins.readFile ./wait-for-http.nu)} \$MAINPID ${lib.getExe pkgs.curl} ${lib.escapeShellArg name} ${url}";

    /**
    The command, for a unit's `ExecReload`, that has an application load its
    configuration again by an HTTP POST, and fails when the application refuses
    it, so that the deployment that brought the configuration fails too.

    # Type

        reloadHttp :: Pkgs -> String -> String -> String

    # Arguments

    pkgs
    : The package set that the service runs with

    name
    : The application's name, for the message when it refuses

    url
    : The address to post to, which answers with status 200 once the
      configuration is loaded
    */
    reloadHttp = pkgs: name: url: "${pkgs.writers.writeNu "idr-reload-http" (builtins.readFile ./reload-http.nu)} ${lib.getExe pkgs.curl} ${lib.escapeShellArg name} ${url}";

    /**
    # Type


        types.timeSpan :: OptionType


    A time span as a whole number and a unit, `s`, `m`, `h` or `d`, such as
    `90s` or `6h`. `seconds` gives its length.
    */
    types.timeSpan = lib.types.strMatching "[0-9]+[smhd]" // {description = "time span such as 90s or 6h";};

    /**
    The seconds in a `types.timeSpan`.

    # Type

        seconds :: String -> Int

    # Arguments

    span
    : The time span
    */
    seconds = span: let
      parts = builtins.match "([0-9]+)([smhd])" span;
    in
      lib.toIntBase10 (lib.head parts)
      * {
        s = 1;
        m = 60;
        h = 3600;
        d = 86400;
      }
      .${
        lib.last parts
      };

    /**
    # Type


        types.byteSize :: OptionType


    A size as a whole number and a binary unit, `KiB`, `MiB` or `GiB`, such
    as `512MiB`. `bytes` gives its length.
    */
    types.byteSize = lib.types.strMatching "[0-9]+(KiB|MiB|GiB)" // {description = "size such as 512MiB";};

    /**
    The bytes in a `types.byteSize`.

    # Type

        bytes :: String -> Int

    # Arguments

    size
    : The size
    */
    bytes = size: let
      parts = builtins.match "([0-9]+)(KiB|MiB|GiB)" size;
    in
      lib.toIntBase10 (lib.head parts)
      * {
        KiB = 1024;
        MiB = 1024 * 1024;
        GiB = 1024 * 1024 * 1024;
      }
      .${
        lib.last parts
      };

    /**
    A Coraza policy for a gateway or one of its callers. Keep the
    declared values, including nulls, when hashing or storing a policy.
    */
    types.corazaPolicy = import ./coraza-policy.nix {inherit lib;};

    /**
    Resolve the mode-dependent settings of a `types.corazaPolicy` for
    the gateway's transport. Resolving them before hashing would change
    the revision of policies with implicit defaults.
    */
    resolveCorazaPolicy = policy: let
      detect = policy.mode == "detect";
      action = lib.defaultTo (
        if detect
        then "ProcessPartial"
        else "Reject"
      );
    in
      policy
      // {
        failureMode = lib.defaultTo (
          if detect
          then "open"
          else "closed"
        ) (policy.failureMode or null);
        requestBodyLimitAction = action (policy.requestBodyLimitAction or null);
        responseBodyLimitAction = action (policy.responseBodyLimitAction or null);
      };

    /**
    The hexadecimal SHA-256 digest of a value serialized by `builtins.toJSON`.
    */
    hashJSON = value: builtins.hashString "sha256" (builtins.toJSON value);

    /**
    Generate a sha512 hash & returns first n letters.

    # Type

    ```
    shortHash :: Int -> String -> String
    ```

    # Arguments

    size
    : Number of characters.

    text
    : Input text
    */
    shortHash = size: text: builtins.substring 0 size (builtins.hashString "sha512" text);

    /**
    A name of at most `limit` characters, as a user's may have, for what
    belongs to the unit `name`: `preferred` where it fits and matches `valid`.
    Otherwise `prefix`, the start of the unit's name with characters other
    than letters, digits, `_` and `-` written as `_`, and a hash of the whole.

    # Example

    ```nix
    boundedName {prefix = "postgresql-"; name = "shop-db";}
    => "postgresql-shop-db"
    boundedName {prefix = "postgresql-"; name = "orders-db-0a1b2c3d4e5f";}
    => "postgresql-orders-db-0-0fc06edf"
    ```

    # Type

    ```
    boundedName :: { prefix :: String, name :: String, preferred :: String, limit :: Int, valid :: String } -> String
    ```

    # Arguments

    prefix
    : What every such name of the module begins with.

    name
    : The unit's name.

    preferred
    : The name where it fits, `prefix + name` by default.

    limit
    : The most characters the name may have, 31 by default.

    valid
    : The regular expression that `preferred` must match: letters, digits, `_`
      and `-` by default.
    */
    boundedName = {
      prefix,
      name,
      preferred ? prefix + name,
      limit ? 31,
      valid ? "[A-Za-z0-9_-]+",
    }: let
      # What the prefix, the separator and the hash leave of the limit.
      room = limit - lib.stringLength prefix - 9;
      start = builtins.substring 0 room name;
      written = lib.concatMapStrings (character:
        if builtins.match "[A-Za-z0-9_-]" character != null
        then character
        else "_") (lib.stringToCharacters start);
      # Without the separators that the cut leaves at its end.
      trimmed = builtins.match "(.*[A-Za-z0-9])[_-]*" written;
      head =
        if trimmed == null
        then written
        else lib.head trimmed;
    in
      assert lib.assertMsg (room > 0) "boundedName: the prefix ${prefix} leaves no room for the start of a name within ${toString limit} characters.";
        if lib.stringLength preferred <= limit && builtins.match valid preferred != null
        then preferred
        else "${prefix}${head}-${idr-lib.shortHash 8 name}";

    /**
    The name of a modular service's unit, as nixpkgs names it: the names of
    the service and its parents joined by `-`, without empty ones.

    # Type

    ```
    serviceUnitName :: String -> String -> String
    ```

    # Arguments

    parent
    : The unit name of the parent service, `""` for a top-level one.

    name
    : The service's name under its parent.
    */
    serviceUnitName = parent: name:
      if name == ""
      then parent
      else if parent == ""
      then name
      else "${parent}-${name}";

    /**
    What `f` takes from each modular service of a machine, nested services
    included, as one list: `f` gets the service's unit name and its
    configuration.

    # Type

    ```
    concatMapServices :: (String -> AttrSet -> [a]) -> AttrSet -> [a]
    ```

    # Arguments

    f
    : A function of the unit name and the service, which returns a list.

    services
    : The machine's `system.services`.

    # Example

    ```nix
    idr-lib.concatMapServices (unit: service: lib.optional service.idr.mesh.enable unit) config.system.services
    ```
    */
    concatMapServices = f: let
      walk = parent: services:
        lib.concatLists (lib.mapAttrsToList (name: service: let
          unit = idr-lib.serviceUnitName parent name;
        in
          f unit service ++ walk unit service.services)
        services);
    in
      walk "";

    /**
    Read the domains of a certificate issued by `idr-update-certs` from its JSON
    SOPS file, where they are saved unencrypted.

    # Type

        certificateDomains :: String -> Path -> [String]

    # Arguments

    name
    : The certificate's name, as in `idr.secrets`

    sopsFile
    : The JSON SOPS file holding the certificate
    */
    certificateDomains = name: given: let
      key = "${name}_domains_unencrypted";
      sopsFile = labFile given;
    in
      # Nix reads JSON, but not YAML.
      if lib.hasSuffix ".json" (toString sopsFile)
      then (lib.importJSON sopsFile).${key} or (throw "Certificate ${name}: ${toString sopsFile} has no ${key}; run idr-update-certs.")
      else throw "Certificate ${name}: domains can only be read from a JSON file, not ${toString sopsFile}.";

    /**
    The public certificate of a certificate authority of `idr.secrets`, as a PEM
    file in the store, for programs that connect to holders of certificates
    that it signed. It changes when the authority is replaced, which restarts
    a unit that names it at the next deployment. Reading it makes no machine a
    recipient of the authority's key.

    # Type

        certificateAuthority :: String -> Path -> Path

    # Arguments

    name
    : The authority's name, as in `idr.secrets`

    sopsFile
    : The JSON SOPS file holding the authority
    */
    certificateAuthority = name: given: let
      key = "${name}_ca_cert_unencrypted";
      sopsFile = labFile given;
    in
      if lib.hasSuffix ".json" (toString sopsFile)
      then builtins.toFile (lib.strings.sanitizeDerivationName "${name}-ca.pem") ((lib.importJSON sopsFile).${key} or (throw "Certificate ${name}: ${toString sopsFile} has no ${key}; it is no certificate authority, or idr-update-certs has not run."))
      else throw "Certificate ${name}: its authority can only be read from a JSON file, not ${toString sopsFile}.";

    /**
    The secret that a source provides under a name, with the source's defaults
    filled in, as `idr.secrets.<name>` gives it.

    # Type

    ```
    secretFrom :: String -> AttrSet -> AttrSet
    ```

    # Arguments

    identity
    : The name that a machine provides the secret under

    source
    : The source, as in `idr.secrets.<name>`
    */
    secretFrom = identity: source:
      (secretWith idr-lib (_: identity)).merge [identity] [
        {
          file = "idr-lib.secretFrom";
          value = source;
        }
      ];

    /**
    What `idr-update-certs` saved for a certificate in a SOPS file, for a
    machine to use: the secrets `cert`, `certKey` and `certPem` and the
    `domains` of a certificate, or the secret `caKey` and the public `caCert`
    of a certificate authority. Use `idr.secrets.<name>.certificate` for
    declared certificates and this function for a SOPS file alone.

    # Example

    ```nix
    system.services.orders.idr.valkey.settings.tls-cert-file = (idr-lib.certificate {name = "tls-orders"; sopsFile = ./certs.enc.json;}).cert;
    ```

    # Type

    ```
    certificate :: { name :: String, sopsFile :: Path, ca :: Bool, recipientMachines :: [AttrSet] } -> AttrSet
    ```

    # Arguments

    name
    : The certificate's name

    sopsFile
    : The SOPS file holding it

    ca
    : Whether it is a certificate authority; read from a JSON file by default

    recipientMachines
    : Machines of other projects that read it
    */
    certificate = {
      name,
      sopsFile,
      ca ? lib.hasSuffix ".json" (toString sopsFile) && (lib.importJSON (labFile sopsFile)) ? "${name}_ca_cert_unencrypted",
      recipientMachines ? [],
      rotationKey ? null,
    }: let
      secret = field:
        idr-lib.secretFrom "${name}_${field}" {
          inherit sopsFile recipientMachines rotationKey;
          format =
            if lib.hasSuffix ".json" (toString sopsFile)
            then "json"
            else "yaml";
        };
    in
      if ca
      then {
        caKey = secret "ca_key";
        caCert = idr-lib.certificateAuthority name sopsFile;
      }
      else {
        cert = secret "cert";
        certKey = secret "cert_key";
        certPem = secret "cert_pem";
        domains = idr-lib.certificateDomains name sopsFile;
      };

    /**
    # Type


        types.sopsSource :: OptionType


    A key in a SOPS file. Unlike a runtime secret reference, another machine can
    read it too when it is a recipient of the file.
    */
    types.sopsSource = lib.types.submodule {
      options = {
        sopsFile = lib.mkOption {
          description = "SOPS file containing the secret.";
          type = lib.types.path;
          apply = labFile;
        };
        key = lib.mkOption {
          description = "Key of the secret in the file.";
          type = lib.types.str;
        };
        format = lib.mkOption {
          description = "Format of the SOPS file.";
          type = lib.types.enum ["yaml" "json" "binary" "dotenv" "ini"];
          default = "json";
        };
      };
    };

    /**
    # Type


        types.certificate :: OptionType


    A certificate declared in a project's `idr.secrets`, as
    `top.config.idr.secrets.<name>.certificate`: its name, SOPS file and the machines of
    other projects that read it.
    */
    types.certificate = lib.mkOptionType {
      name = "certificate";
      description = "certificate declared in idr.secrets";
      check = value: lib.isAttrs value && value ? name && value ? sopsFile && value ? recipientMachines;
      # Several modules may name the same certificate.
      merge = loc: defs: oneCertificate "The option `${lib.showOption loc}' in ${lib.showFiles (lib.getFiles defs)}" (map (def: def.value) defs);
    };

    /**
    # Type


        types.certificates :: OptionType


    Certificates issued by `idr-update-certs`, by name: a list of their
    declarations (`types.certificate`), or an attribute set of declarations or
    SOPS files.
    */
    types.certificates =
      lib.types.coercedTo
      (lib.types.listOf idr-lib.types.certificate)
      (certificates: lib.mapAttrs (name: oneCertificate "Certificate ${name}") (lib.groupBy (certificate: certificate.name) certificates))
      (lib.types.attrsOf (lib.mkOptionType {
        name = "certificateOrFile";
        description = "certificate declared in idr.secrets, or its SOPS file";
        check = value: lib.types.path.check value || idr-lib.types.certificate.check value;
        merge = loc: defs: oneCertificate "The option `${lib.showOption loc}' in ${lib.showFiles (lib.getFiles defs)}" (map (def: def.value) defs);
      }));

    /**
    The range containing the mesh addresses of a service's instances, as
    text.

    # Example

    ```nix
    meshRange { ipv6Prefix = "fd00:1234:5678"; id = "aaaabbbbcccc"; }
    => "fd00:1234:5678:aaaa:bbbb:cccc::/96"
    ```
    */
    meshRange = service: let
      range = idr-lib.envoySourceRange service;
    in "${range.address_prefix}/${toString range.prefix_len}";

    /**
    The Envoy CIDR range containing the mesh addresses of a service's
    instances. Use it in a filter chain's `direct_source_prefix_ranges`.

    # Example

    ```nix
    envoySourceRange { ipv6Prefix = "fd00:1234:5678"; id = "aaaabbbbcccc"; }
    => { address_prefix = "fd00:1234:5678:aaaa:bbbb:cccc::"; prefix_len = 96; }
    ```
    */
    envoySourceRange = {
      ipv6Prefix,
      id,
      ...
    }: {
      address_prefix = "${ipv6Prefix}:${lib.concatMapStringsSep ":" (offset: builtins.substring offset 4 id) [0 4 8]}::";
      prefix_len = 96;
    };

    /**
    Describe the public outputs of an operator's mesh signing key. Give this
    to the enrolled machines and the RBAC controller. Neither needs the
    secret file as a runtime credential.
    */
    meshAuthority = signer: let
      owner = signer.generation or {};
    in
      assert lib.assertMsg ((owner.generate.ssh.type or null) == "ed25519" && owner.part == "private" && !owner.next && lib.hasSuffix ".${idr-lib.lab.infix}.json" (toString owner.file))
      "A mesh authority needs a generated Ed25519 SSH key in its own JSON SOPS file."; {inherit (owner) file key;};

    types.meshAuthority = lib.types.submodule {
      options = {
        file = lib.mkOption {
          type = lib.types.path;
          description = "JSON SOPS file containing the public verification material.";
        };
        key = lib.mkOption {
          type = lib.types.nonEmptyStr;
          description = "Field name of the authority in its owning project.";
        };
      };
    };

    /**
    Derive etcd users and roles for the mesh agents of some machines in one of
    their `idr.mesh.etcd` clusters, for `idr.etcd.clusters.<name>.rbac`. Each
    machine that enables the mesh and declares that cluster gets its own user
    and role named after the cluster's `username`. With signed authorization
    the role starts with one request key. Otherwise its service permissions
    are fixed at evaluation. Both modes grant read and write on hosted
    services and read on their peers. The user's
    password is the cluster's `password` when that is a secret source: RBAC
    machines of the same project become recipients of its SOPS file, and
    those of other projects must be listed in its `recipientMachines`. When it
    is a secret reference, set the user's `password` on the RBAC machine
    yourself.

    # Example

    ```nix
    idr.etcd.clusters.main.rbac = lib.mkMerge [
      { ... }
      (idr-lib.meshRbac "main" self.nixosConfigurations)
    ];
    ```

    # Type

    ```
    meshRbac :: String -> AttrSet -> { roles :: AttrSet, users :: AttrSet }
    ```

    # Arguments

    cluster
    : The name of the cluster in `idr.mesh.etcd`

    nixosConfigurations
    : The machines that may use the cluster
    */
    meshRbac = import ./mesh-rbac.nix {inherit lib;};

    /**
    Helpers for the configuration of Grafana Alloy, which `idr.alloy`
    renders from Nix attributes.

    `alloy.expr` writes a reference or a call as it stands, such as
    `expr "loki.write.k_logs.receiver"`. `alloy.block` makes a nested block
    of a body, where a plain attribute set is an object, and
    `alloy.labeled` one with a label; a list of blocks repeats the block. A
    body is an attribute set, or a list of them where the order of its
    blocks matters. An attribute that is null is left out, and a secret
    becomes the content of its file, read when Alloy runs.

    `alloy.sinkModules` gives the modules that a backend imports: the
    `module` of one sink on every machine that runs the collector, since
    each machine's module also carries what only that machine declares.

    `alloy.dashboards` gives a Grafana's `dashboards` and `folders`: the
    dashboards of the sources of every machine that runs the collector,
    whose inputs reach a data source of the Grafana. `datasources` maps
    each data source's uid to the sink, or the sinks, whose tenant it
    reads; a sink of the kind `otlp` needs `{sinks = [...]; signal = ...;}`.
    Each input gets the data sources that receive its signal from its
    source, by the routes of each machine. A dashboard with no input bound
    is left out. The dashboard's uid is `<source>-<name>`, or a shortened
    form with a hash; each folder title of the declarations becomes a
    folder below `folder`, the Grafana's root folder when null. `exclude`
    leaves out dashboards by `<source>/<name>`.

    # Example

    ```nix
    system.services.loki.imports =
      [idr.modules.service.loki]
      ++ idr-lib.alloy.sinkModules {service = "alloy"; sink = "logs";} self.nixosConfigurations;
    ```

    ```nix
    system.services.grafana.idr.grafana = {
      inherit
        (idr-lib.alloy.dashboards {
          service = "alloy";
          datasources = {logs = "logs"; metrics = "metrics";};
        } self.nixosConfigurations)
        dashboards
        folders
        ;
    };
    ```

    # Type

    ```
    alloy.expr :: String -> Expr
    alloy.block :: (AttrSet | [AttrSet]) -> Block
    alloy.labeled :: String -> (AttrSet | [AttrSet]) -> Block
    alloy.render :: { blocks :: AttrSet, components :: AttrSet } -> String
    alloy.secrets :: Any -> [Secret]
    alloy.sinkModules :: { service :: String, sink :: String, id :: String | Null } -> AttrSet -> [Module]
    alloy.dashboards :: { service :: String, datasources :: AttrSet, folder :: String | Null, exclude :: [String] } -> AttrSet -> { dashboards :: AttrSet, folders :: AttrSet }
    ```

    # Arguments

    service
    : The collector's name in `system.services`

    sink
    : The sink's name in the collector's `idr.alloy.sinks`

    id
    : The mesh ID that the backend's sinks name, its own or its
      gateway's, to skip machines whose sink of that name leads to another
      backend; without it, such a machine fails the backend's assertion

    nixosConfigurations
    : The machines that may run the collector; others are skipped
    */
    alloy = import ./alloy.nix {
      inherit lib;
      inherit (idr-lib) isSecret;
    };

    /**
    Kubernetes credential types, kubeconfigs, control plane certificates, worker
    enrollment and controller signer flags.
    */
    kubernetes = import ../kubernetes-pki {inherit lib idr-lib;};
  })
