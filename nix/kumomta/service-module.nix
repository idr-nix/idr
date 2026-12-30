# KumoMTA deployed as upstream's reference
# configuration: its policy helpers read the data of idr.kumomta, in their own
# formats, and policy/init.lua adds what the mesh gives, its clients by their
# addresses and delivery to them.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret mapSettingsSecrets;
  cfg = config.idr.kumomta;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  mesh = config.idr.mesh;
  meshId = mesh.id;
  capture =
    if mesh.enable
    then cfg.capture
    else null;
  clients =
    if mesh.enable
    then cfg.clients
    else {};
  local = capture != null && capture.mode == "local";
  prefix = mesh.ipv6Prefix;

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."idr.json".path));
  # The dynamic user and state directory, of at most 31 characters, as user
  # names are.
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,22}" unit != null
    then "kumomta-${unit}"
    else "kumomta-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  # kumod's administration and metrics, on every address of the workload.
  adminPort = 8000;
  # The configuration that kumod runs with: a copy of the deployed one, made
  # as it starts and reloads. A process whose restart a deployment defers,
  # for rolling restarts, keeps its own until then: the new one may name
  # secrets that only the restart lets it read.
  pinned = "/run/${instance}/idr.json";

  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;
  data = description:
    mkOption {
      type = types.attrsOf json;
      default = {};
      inherit description;
    };

  # A client's addresses on the mesh: its instances are in the /96 of its ID.
  network = client: "${prefix}:${lib.concatMapStringsSep ":" (offset: builtins.substring offset 4 client.meshId) [0 4 8]}::";
  receiving = lib.filterAttrs (_: client: client.receive.domains != []) clients;
  received = lib.concatLists (lib.mapAttrsToList (name: client: map (domain: {inherit name client domain;}) client.receive.domains) receiving);

  isObject = value: lib.isAttrs value && !(value ? outPath) && !(isSecret value);
  twilio = cfg.twilio != {};
  paired = account: account.apiKeySecret.source.rotationKey.publicId or false;
  # A Lua session can outlive a deployment. Give it one atomic snapshot
  # of the matching generated SID and secret at request time.
  accounts = lib.mapAttrs (provider: account:
    if paired account
    then let
      sid = account.apiKeySecret.publicKey;
    in {
      apiKeySid = sid;
      apiKeySecret = top.idr-lib.secretFrom "svc-${unit}--twilio-${top.idr-lib.shortHash 16 provider}" {
        secrets.KEY = account.apiKeySecret;
        template = "${sid}\n$KEY";
      };
      paired = true;
    }
    else account)
  cfg.twilio;
  datasets = {
    inherit (cfg) listener spool logs queues shaping dkim listenerDomains;
    twilio = lib.mapAttrs (_: account: account.apiKeySecret) accounts;
  };
  # A client module declares the gateway as its peer with this.
  peerModule = id: config.idr.mesh.peers.${id}.module;
  # Put all selectors first to keep group membership stable on a switch.
  # Comparing a prepared secret with its signing reference would force its
  # public key while building the plan that generates it.
  dkimKeys = map (key: key.privateKey) (lib.concatMap lib.attrValues (lib.attrValues cfg.dkimKeys));
  secrets =
    dkimKeys
    ++ (top.idr-lib.secretSettings {
      inherit pkgs;
      name = "kumomta";
      settings = datasets;
    }).secrets;
  # The secrets that the policy may read too.
  groups = lib.unique (map (secret: secret.group) (secrets ++ lib.attrValues config.idr.secrets));

  listener =
    cfg.listener
    // {
      relay_hosts = (cfg.listener.relay_hosts or ["127.0.0.1" "::1"]) ++ map (client: "${network client}/96") (lib.attrValues clients);
    }
    // lib.optionalAttrs (clients != {}) {
      # A client's connections carry its name.
      peer = lib.recursiveUpdate (cfg.listener.peer or {}) (lib.mapAttrs' (name: client: lib.nameValuePair "${network client}/96" {meta.x_idr_client = name;}) clients);
    };
  # Listener parameters that kumod reads before it asks for the dynamic ones,
  # anywhere in the parameters, as in peer blocks.
  proxied = value: lib.optional (value ? require_proxy_protocol) value.require_proxy_protocol ++ lib.concatMap proxied (lib.filter isObject (lib.attrValues value));
  # Deferred queueing skips smtp_server_message_received, and deferred
  # spooling skips the save before the SMTP reply.
  deferred = params:
    (params.deferred_queue or false)
    == true
    || (params.deferred_spool or false) == true
    || lib.any deferred (lib.attrValues (params.peer or {}))
    || lib.any deferred (lib.attrValues (params.via or {}));
  # The files that the configuration names, by their store paths.
  files = path:
    {
      listener = path "listener.json";
      queues = path "queues.json";
      shaping = ["${cfg.package}/share/kumomta/policy-extras/shaping.toml" (path "shaping.json")];
      policy = path "policy.lua";
    }
    // lib.optionalAttrs (cfg.dkim != {}) {dkim = path "dkim.json";}
    // lib.optionalAttrs (cfg.listenerDomains != {}) {listenerDomains = path "listener-domains.json";};
  settings = secretPath: path: monitor:
    {
      clients =
        lib.mapAttrs (_: client: {
          inherit (client) meshId;
          senders = map lib.toLower client.senders;
        })
        clients;
      twilio = mapSettingsSecrets secretPath accounts;
      received = lib.listToAttrs (map (entry:
        lib.nameValuePair (lib.toLower entry.domain) {
          domain = lib.toLower entry.domain;
          name = "${entry.client.meshId}.mesh";
          peers = "/run/idr-mesh/peers/${entry.client.meshId}.json";
          network = network entry.client;
          inherit (entry.client.receive) port;
        })
      received);
      # A leftover capture queue needs an unreachable destination even
      # after leaving the mesh. An unscoped link-local address cannot route.
      gatewayNetwork =
        if mesh.enable
        then network {inherit meshId;}
        else "fe80::";
      inherit monitor;
    }
    // startup secretPath
    // files path;
  # What kumod applies as it starts only.
  startup = secretPath: {
    spool = mapSettingsSecrets secretPath cfg.spool;
    logs = mapSettingsSecrets secretPath cfg.logs;
    tsa = cfg.tsa.enable;
    capture =
      if capture == null
      then null
      else {
        inherit (capture) mode port;
        name = "${capture.meshId}.mesh";
        peers = "/run/idr-mesh/peers/${capture.meshId}.json";
        network = network capture;
      };
  };
  contents = secretPath: {
    "listener.json" = mapSettingsSecrets secretPath listener;
    "queues.json" = mapSettingsSecrets secretPath cfg.queues;
    "shaping.json" = mapSettingsSecrets secretPath cfg.shaping;
    "dkim.json" = mapSettingsSecrets secretPath dkim;
    "listener-domains.json" = mapSettingsSecrets secretPath cfg.listenerDomains;
  };
  stored = secretPath:
    lib.mapAttrs (name: value: pkgs.writeText "kumomta-${name}" (builtins.toJSON value)) (contents secretPath)
    // {"policy.lua" = pkgs.writeText "kumomta-policy.lua" "local kumo = require 'kumo'\n${cfg.policy}";};
  deployed = stored (secret: toString secret.path);

  # What the build validates: the same data, with KumoMTA's own validation,
  # and keys made for it, with which the DKIM helper signs a message for each
  # domain. Other files of the machine are named, not read.
  validationKeys = pkgs.runCommand "kumomta-validation-keys" {nativeBuildInputs = [pkgs.openssl];} ''
    mkdir $out
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out $out/rsa.pem
    openssl genpkey -algorithm ED25519 -out $out/ed25519.pem
  '';
  signerKeys = entry:
    if entry ? filename
    then
      entry
      // {
        filename =
          if (entry.algo or null) == "ed25519"
          then "${validationKeys}/ed25519.pem"
          else "${validationKeys}/rsa.pem";
      }
    else entry;
  validationFiles =
    stored (_: "/run/kumomta-validation/secret")
    // {
      "dkim.json" = pkgs.writeText "kumomta-validation-dkim.json" (builtins.toJSON (let
        rendered = mapSettingsSecrets (_: "/run/kumomta-validation/secret") dkim;
      in
        rendered
        // lib.optionalAttrs (rendered ? domain) {domain = lib.mapAttrs (_: signerKeys) rendered.domain;}
        // lib.optionalAttrs (rendered ? signature) {signature = lib.mapAttrs (_: signerKeys) rendered.signature;}));
    };
  # The queue helper's validation wants its data among the monitored files.
  validationConfig = pkgs.writeText "kumomta-validation.json" (builtins.toJSON (settings (_: "/run/kumomta-validation/secret") (name: "${validationFiles.${name}}") (map toString (lib.attrValues validationFiles))));
  # The epoch changes with the pinned configuration, which names the data in
  # the store, and with the clients' ready instances.
  monitor = [pinned] ++ lib.optional mesh.enable "/run/idr-mesh/peers/*.json";
  deployedConfig = pkgs.writeText "kumomta.json" (builtins.toJSON (settings (secret: toString secret.path) (name: "${deployed.${name}}") monitor));
  luaPath = "${./policy}/?.lua;${cfg.package}/share/kumomta/?.lua;;";
  validated =
    if pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then
      pkgs.runCommand "kumomta.json" {
        IDR_KUMOMTA_CONFIG = validationConfig;
        LUA_PATH = luaPath;
        KUMO_NODE_ID = "00000000-0000-4000-8000-000000000000";
      } ''
        export STATE_DIRECTORY=$TMPDIR/state
        mkdir $STATE_DIRECTORY
        # kumod parses /etc/resolv.conf as it configures any resolver, and
        # the build has none. One that answers nothing stands in: the shaping
        # helper's lookups of MX hosts fail, with warnings.
        printf 'nameserver 127.0.0.1\noptions timeout:1 attempts:1\n' > resolv.conf
        LD_PRELOAD=${pkgs.libredirect}/lib/libredirect.so NIX_REDIRECTS=/etc/resolv.conf=$PWD/resolv.conf \
          ${lib.getExe' cfg.package "kumod"} --policy ${./policy}/init.lua --validate
        cp ${deployedConfig} $out
      ''
    else deployedConfig;

  retention = pkgs.writers.writeNu "kumomta-log-retention" ''
    def main [directory: path, days: int] {
      if not ($directory | path exists) { return }
      let cutoff = (date now) - ($days * 1day)
      # kumod makes a segment read-only once it has closed it.
      glob $"($directory)/**/*" --no-dir
      | each {|file| ls --long --full-paths $file | first }
      | where {|file| $file.modified < $cutoff and ($file.mode | str substring 1..1) == "-" }
      | each {|file| rm $file.name }
      | ignore
    }
  '';

  # The signer needs the headers to sign.
  dkim = lib.optionalAttrs (cfg.dkim != {}) (lib.recursiveUpdate {base.headers = ["From" "To" "Subject" "Date" "Message-ID" "MIME-Version" "Content-Type" "Sender"];} cfg.dkim);

  # The application's options: where it submits.
  clientOptions = {
    _class = "service";
    key = "${toString ./service-module.nix}#client-options";
    options.idr.kumomta-client = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          host = mkOption {
            type = types.str;
            readOnly = true;
            description = "Name of the gateway's instances that take mail, to submit to over SMTP without TLS or authentication.";
          };
          port = mkOption {
            type = types.port;
            readOnly = true;
            description = "Port of the gateway's SMTP listener.";
          };
        };
      });
      default = {};
      description = "The KumoMTA gateways that the service sends mail through, by its client name in each.";
    };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  # The client's options too, for the option reference.
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    (lib.modules.importApply ./dkim.nix top)
    top.self.modules.service.telemetry
    clientOptions
    (top.idr-lib.blockSecretRotation "KumoMTA on ${unit} needs a matching Twilio SID and secret. Issue them together with generate.public."
      (lib.concatMap (account: lib.optional (!paired account) account.apiKeySecret) (lib.attrValues cfg.twilio)))
  ];

  options.idr.kumomta = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.kumomta;
      defaultText = "idr's kumomta package";
      description = "KumoMTA package, with `kumod`, `kcli` and `tsa-daemon`.";
    };

    hostname = mkOption {
      type = types.nonEmptyStr;
      example = "mx1.example.com";
      description = ''
        Name for the SMTP greeting and EHLO. Use the public addresses'
        PTR name for internet delivery. A local gateway can use an internal name.
      '';
    };

    capture = mkOption {
      default = null;
      description = "Capture accepted SMTP transactions in a shared Mailpit inbox.";
      type = types.nullOr (types.submodule {
        options = {
          mode = mkOption {
            type = types.enum ["local" "copy"];
            description = "Deliver only to Mailpit and receiving mesh clients in local mode, or keep external delivery too in copy mode.";
          };
          meshId = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            description = "Mesh ID of the inbox.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "WireGuard preshared key shared with the inbox.";
          };
          port = mkOption {
            type = types.port;
            default = 1025;
            description = "SMTP port of the inbox.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Import on the inbox to run Mailpit and accept SMTP from the gateway replicas.";
          };
        };
        config.module = {
          _class = "service";
          key = "${toString ./service-module.nix}#capture#${meshId}";
          imports = [top.self.modules.service.mailpit (peerModule capture.meshId)];
          idr.mesh.id = capture.meshId;
          idr.mesh.peers.${meshId}.inbound.smtp = {
            proto = "tcp";
            inherit (capture) port;
          };
          idr.mailpit.smtpPort = capture.port;
        };
      });
    };

    clients = mkOption {
      type = types.attrsOf (types.submodule ({
        name,
        config,
        ...
      }: let
        client = config;
      in {
        options = {
          meshId = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            example = "a1a1a1a1a1a1";
            description = "Mesh ID of the client's service. The gateway knows its instances by their addresses in `<ipv6Prefix>:<meshId>::/96`.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "WireGuard preshared key shared with the client. Use `generate.wireguard.psk = true` on its secret. The client module carries its source to the client machine.";
          };
          senders = mkOption {
            type = types.listOf types.str;
            default = [];
            example = ["example.com" "billing@example.org"];
            description = ''
              Domains, without their subdomains, and addresses that the
              client may use as envelope sender and in every mailbox of the
              From header; `"*"` allows any, but the gateway signs only mail
              whose From the other entries list. The gateway refuses other
              mail of the client with the temporary error 451 4.7.1. A null
              envelope sender passes, and its From is checked.
            '';
          };
          receive = {
            domains = mkOption {
              type = types.listOf types.nonEmptyStr;
              default = [];
              example = ["billing.example.com"];
              description = ''
                Domains whose mail the gateway accepts, from the internet and
                from its clients, and delivers to the client's ready instances
                over the mesh, without TLS. While none is ready, the mail
                waits in the gateway's queue; its queue's `retry_interval`
                defaults to 1 minute and `max_retry_interval` to 5 minutes.
                A wildcard such as `*.example.com` matches subdomains.
                Each domain belongs to one client.
              '';
            };
            port = mkOption {
              type = types.port;
              default = 25;
              description = "Port of the client's SMTP server that takes the mail of `receive.domains`.";
            };
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = ''
              Module for the client's service to import, from any machine
              that runs the gateway. It declares the gateway as the service's
              mesh peer with the PSK, opens `receive.port` to the gateway
              when the client receives mail, and sets
              `idr.kumomta-client.<name>` in the service.
            '';
          };
        };
        config.module = {config, ...}: {
          _class = "service";
          key = "${toString ./service-module.nix}#client#${meshId}#${name}";
          imports = [
            top.self.modules.service.mesh
            clientOptions
            (peerModule client.meshId)
          ];
          assertions = [
            {
              assertion = config.idr.mesh.id == client.meshId;
              message = "The service with mesh ID ${config.idr.mesh.id} imports idr.kumomta.clients.${name}.module of the gateway ${meshId}, whose meshId is ${client.meshId}.";
            }
          ];
          idr.mesh.peers.${meshId}.inbound.smtp = lib.mkIf (client.receive.domains != []) {
            proto = "tcp";
            inherit (client.receive) port;
          };
          idr.kumomta-client.${name} = {
            host = "${meshId}.mesh";
            port = 25;
          };
        };
      }));
      default = {};
      description = ''
        Mesh services that send mail through the gateway, or receive mail from
        it, by a name of lowercase letters, digits and dashes. The name is the
        client's tenant in KumoMTA's queues and logs. The gateway makes each
        client its mesh peer and opens its SMTP port to it.
      '';
    };

    listener = data ''
      Parameters of `kumo.start_esmtp_listener` for the SMTP listener on
      `[::]:25`, which apply to each new connection. IDR sets `listen`, makes
      `hostname` default to `idr.kumomta.hostname`, adds the clients' networks
      to `relay_hosts` (by default loopback) and adds a `peer` block for each
      client. IPv4 peers have IPv4-mapped addresses, as
      `::ffff:203.0.113.0/120`, except in a message's `received_from`. A
      change reloads kumod, one of `max_connections` or
      `require_proxy_protocol` restarts it.
    '';
    spool = data ''
      Parameters of `kumo.define_spool` for the `data` and `meta` spools in
      the state directory. IDR sets `name` and `path`; `kind` defaults to
      `"RocksDB"` and `min_free_inodes` to 0, for filesystems that count no
      inodes. With `flush = true`, IDR also requests synchronous writes of
      the message and metadata before SMTP acceptance. A change restarts kumod.
    '';
    logs = data ''
      Parameters of `kumo.configure_local_logs`. IDR sets `log_dir` to `logs`
      in the state directory; `max_segment_duration` defaults to
      `"5 minutes"` and `min_free_inodes` to 0. A change restarts kumod.
    '';
    logRetentionDays = mkOption {
      type = types.nullOr types.ints.positive;
      default = 30;
      description = "Days for which the completed segments of the logs are kept; null keeps them.";
    };
    queues = data ''
      Data of KumoMTA's queue helper, as in its `queues.toml`. The client's
      name is a message's tenant, unless `default_tenant` or `tenant_header`
      give another. A change reloads kumod.
    '';
    twilio = mkOption {
      default = {};
      description = ''
        Twilio Email accounts by routing domain. A matching `routing_domain`
        in the queue data selects HTTPS submission to comms.twilio.com
        for external mail from a declared mesh client. Keep each name
        bound to the same account for the life of its queued mail.
      '';
      type = types.attrsOf (types.submodule {
        options = {
          apiKeySid = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Twilio API key SID for email submission and delivery status queries. Leave null to use the public output of apiKeySecret's generator.";
          };
          apiKeySecret = mkOption {
            type = top.idr-lib.types.secret;
            description = "Runtime file containing the secret of this Twilio API key. A script with generate.public also supplies the SID.";
          };
        };
      });
    };
    shaping = data ''
      Data of KumoMTA's shaping helper, as in a `shaping.toml`, which applies
      after KumoMTA's default rules. `default.ehlo_domain` defaults to
      `idr.kumomta.hostname`, and each domain that a client receives to
      delivery without TLS and MTA-STS. A change reloads kumod.
    '';
    dkim = data ''
      Data of KumoMTA's DKIM helper, as in its `dkim_data.toml`, with each
      key as a secret in `filename`. `base.headers` defaults to From, To,
      Subject, Date, Message-ID, MIME-Version, Content-Type and Sender. IDR
      signs the mail of its clients only. A change reloads kumod.
    '';
    listenerDomains = data ''
      Data of KumoMTA's listener domains helper, as in its
      `listener_domains.toml`. Each domain that a client receives defaults to
      `relay_to = true`. A change reloads kumod.
    '';

    policy = mkOption {
      type = types.lines;
      default = "";
      example = ''
        kumo.on('smtp_server_message_received', function(msg)
          msg:remove_all_named_headers 'X-Internal'
        end)
      '';
      description = ''
        Lua that kumod runs as it loads its policy, in KumoMTA's terms, with
        `kumo` as KumoMTA's module, before IDR sets up the helpers. Handlers
        of `init`, `smtp_server_ehlo` and `smtp_server_message_received` run
        after IDR's; for a message, after the sender check and the queue
        helper and before DKIM signing. With capture, the operator's
        `smtp_server_split_transaction` determines the ordinary batches.
        The capture batch skips message edits, signing and the handlers
        of `requeue_message`, `spool_message_enumerated` and
        `throttle_insert_ready_queue` so a fallback relay cannot take it.
        `get_queue_config` handlers run after IDR's for received domains and
        before the queue helper's. An event that IDR or a helper handles
        itself fails the build: `smtp_server_get_dynamic_parameters`,
        `get_egress_path_config`, and `get_listener_domain` while
        `listenerDomains` or a received domain is set. Secrets of the
        service's `idr.secrets` are readable by their paths. A change of one
        only reloads kumod, so give one that an `init` handler reads, which
        runs at start only, its `restartTarget` in the service's
        `idr.secrets-restarts`. The build runs the policy and its `init`
        handlers with `_VALIDATING_CONFIG` true, without those files. A change
        restarts kumod.
      '';
    };

    tsa.enable = lib.mkEnableOption "KumoMTA's traffic shaping automation daemon in the workload, with the shaping data: kumod publishes its deliveries' results to it and follows its rules";
  };

  config = {
    assertions = let
      ids = map (client: client.meshId) (lib.attrValues clients) ++ lib.optional (capture != null) capture.meshId;
      domains = map (entry: lib.toLower entry.domain) received;
      owned = lib.filter (path: lib.hasAttrByPath path cfg) [["listener" "listen"] ["spool" "name"] ["spool" "path"] ["logs" "log_dir"]];
    in [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "KumoMTA service ${unit} needs a private network namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
      }
      {
        assertion = mesh.enable || (cfg.clients == {} && cfg.capture == null && !twilio);
        message = "KumoMTA service ${unit} needs the mesh for clients, capture and Twilio delivery. Outside the mesh use the SMTP listener and native routing settings.";
      }
      {
        assertion = lib.all (name: builtins.match "[a-z0-9][a-z0-9-]*" name != null) (lib.attrNames cfg.clients);
        message = "idr.kumomta.clients of service ${unit} are named with lowercase letters, digits and dashes.";
      }
      {
        assertion = !mesh.enable || (lib.allUnique ids && !(lib.elem meshId ids));
        message = "idr.kumomta.clients and capture of service ${unit} have one mesh ID each, other than the gateway's.";
      }
      {
        assertion = lib.allUnique domains;
        message = "idr.kumomta.clients of service ${unit}: each domain of receive.domains belongs to one client.";
      }
      {
        assertion = (capture == null && !twilio && (cfg.spool.flush or false) != true) || !deferred (mapSettingsSecrets (secret: toString secret.path) cfg.listener);
        message = "idr.kumomta of service ${unit}: capture, Twilio and spool.flush require deferred_queue and deferred_spool to be off throughout listener, including peer and via blocks.";
      }
      {
        assertion = lib.all (account:
          if paired account
          then account.apiKeySid == null && builtins.match "SK[0-9a-fA-F]{32}" account.apiKeySecret.publicKey != null
          else account.apiKeySid != null)
        (lib.attrValues cfg.twilio);
        message = "idr.kumomta.twilio of service ${unit}: provide apiKeySid for a manual secret. With generate.public, leave apiKeySid unset and output the Twilio key SID.";
      }
      {
        assertion = lib.all (name: builtins.match "[a-zA-Z0-9._-]+" name != null && !lib.hasSuffix ".idr-twilio.invalid" name) (lib.attrNames cfg.twilio);
        message = "idr.kumomta.twilio of service ${unit}: use a routing domain of letters, digits, dots, underscores and dashes outside the reserved .idr-twilio.invalid suffix.";
      }
      {
        assertion = owned == [];
        message = "idr.kumomta of service ${unit}: ${lib.concatMapStringsSep ", " (lib.concatStringsSep ".") owned} are IDR's to set.";
      }
    ];

    idr.kumomta = {
      listener.hostname = lib.mkDefault cfg.hostname;
      spool = {
        kind = lib.mkDefault "RocksDB";
        min_free_inodes = lib.mkDefault 0;
      };
      logs = {
        max_segment_duration = lib.mkDefault "5 minutes";
        min_free_inodes = lib.mkDefault 0;
      };
      shaping = lib.mkMerge ([{default.ehlo_domain = lib.mkDefault cfg.hostname;}]
        ++ map (entry: {
          ${lib.toLower entry.domain} = {
            mx_rollup = lib.mkDefault false;
            enable_tls = lib.mkDefault "Disabled";
            enable_mta_sts = lib.mkDefault false;
          };
        })
        received);
      listenerDomains = lib.mkMerge (map (entry: {${lib.toLower entry.domain}.relay_to = lib.mkDefault true;}) received);
      # Mail that waited for a client's instances follows them soon.
      queues.queue = lib.mkMerge (map (entry: {
          ${lib.toLower entry.domain} = {
            retry_interval = lib.mkDefault "1 minute";
            max_retry_interval = lib.mkDefault "5 minutes";
          };
        })
        received);
    };

    idr.mesh = lib.mkIf mesh.enable {
      instanceName = lib.mkDefault {generate = true;};
      peers = lib.mkMerge (lib.optional (capture != null) {
          ${capture.meshId}.psk = capture.psk;
        }
        ++ lib.mapAttrsToList (_: client: {
          ${client.meshId} = {
            inherit (client) psk;
            inbound.smtp = {
              proto = "tcp";
              port = 25;
            };
          };
        })
        cfg.clients);
      # Fails too while the spool or the logs lack space.
      healthChecks.kumod.http = {
        port = adminPort;
        path = "/api/check-liveness/v1";
      };
      units = lib.optional cfg.tsa.enable "tsa";
    };
    idr.network = {
      units = lib.optional (!mesh.enable && cfg.tsa.enable) "tsa";
      onResolversChange = lib.mkIf (!local) "restart";
      # Outside the mesh a shared namespace also shares uplink grants.
      dns.upstream = lib.mkIf (mesh.enable && !local) (lib.mkDefault "physical");
      links = lib.mkIf (mesh.enable && !local) {
        physical.routes = top.idr-lib.uplinkRoutes {
          smtp = {
            proto = "tcp";
            port = 25;
          };
          mta-sts = {
            proto = "tcp";
            port = 443;
          };
        };
      };
    };

    idr.stateDirectories = {
      default = "/var/lib/private/${instance}";
      tsa = lib.mkIf cfg.tsa.enable "/var/lib/private/${instance}-tsa";
    };

    idr.telemetry = let
      own = ''source=${builtins.toJSON unit},endpoint="kumomta"'';
      receipts = ''source=${builtins.toJSON unit},endpoint="files"'';
      # All deliveries by SMTP. The other services are their parts by
      # destination, and the records that log hooks and TSA get. The exporter's
      # label is exported_service if the operator's telemetry labels have one.
      smtp = metric: let
        by = label: ''increase(${metric}{${own},${label}="smtp_client"}[15m])'';
      in "sum by (machine, source) (${by "service"} or ${by "exported_service"})";
      # Mail for Twilio does not leave by SMTP.
      submitted = ''sum by (machine, source) (increase(total_messages_delivered_by_provider{${own},provider=~".+[.]idr-twilio[.]invalid"}[15m]))'';
      # The queues of log hooks and TSA hold such records.
      queued = ''queued_count_by_provider{${own},provider!~".+[.](log_hook|tsa[.]kumomta)"}'';
    in {
      metrics.twilio = lib.mkIf twilio {
        format = "prometheus";
        file = "/run/${instance}/twilio.prom";
      };
      alerts."idr-twilio-${builtins.substring 0 12 (builtins.hashString "sha256" unit)}" = lib.mkIf twilio {
        rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrTwilioDeliveryFailed = {
            expr = ''idr_kumomta_twilio_receipts{${receipts},status=~"expired|failed|unknown|UNDELIVERED|FAILED|CANCELED"} > 0'';
            annotations.summary = "Twilio mail for {{ $labels.client }} on {{ $labels.machine }} has a failed or unconfirmed submission or delivery.";
          };
          IdrTwilioAccountPaused = {
            expr = "idr_kumomta_twilio_pause{${receipts}} > 0";
            annotations.summary = "Twilio route {{ $labels.provider }} on {{ $labels.machine }} paused after HTTP {{ $labels.status }}.";
          };
          IdrTwilioTrackingDelayed = {
            expr = "idr_kumomta_twilio_scan_lag_seconds{${receipts}} > 120 or time() - idr_kumomta_twilio_last_scan_seconds{${receipts}} > 120";
            annotations.summary = "Twilio delivery tracking on {{ $labels.machine }} is over two minutes behind.";
          };
        };
      };
      metrics.kumomta = {
        format = "prometheus";
        tcp = {
          address = "::1";
          port = adminPort;
        };
      };
      alerts."idr-kumomta-${builtins.substring 0 12 (builtins.hashString "sha256" unit)}".rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrKumoMTAQueueStalled = {
          expr = "sum by (machine, source) (${queued}) > 0 unless on (machine, source) (${smtp "total_messages_delivered"} > 0 or ${submitted} > 0)";
          for = "15m";
          annotations.summary = "KumoMTA {{ $labels.source }} on {{ $labels.machine }} has queued mail and no successful deliveries.";
        };
        IdrKumoMTADeliveryFailures = {
          expr = "${smtp "total_messages_fail"} > 10";
          annotations.summary = "KumoMTA {{ $labels.source }} on {{ $labels.machine }} has over ten permanent delivery failures in 15 minutes.";
        };
      };
    };

    idr.secrets-used = secrets;
    # KumoMTA reads its keys, certificates and passwords again by itself; a
    # new epoch makes it do so at once.
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) (secrets ++ lib.attrValues config.idr.secrets));

    configData."idr.json".source = validated;

    process.argv = [(lib.getExe' cfg.package "kumod") "--policy" "${./policy}/init.lua"];

    systemd.service = {
      description = "KumoMTA mail gateway ${unit}";
      wants = lib.optional (!mesh.enable && cfg.tsa.enable) "${unit}-tsa.service";
      environment = {
        IDR_KUMOMTA_CONFIG = pinned;
        LUA_PATH = luaPath;
        KUMO_NODE_ID_PATH = "/var/lib/${instance}/nodeid";
      };
      # New connections, messages and queues follow the data in a new epoch;
      # kumod applies the rest as it starts.
      reloadTriggers = [deployedConfig];
      restartTriggers = [
        deployed."policy.lua"
        (builtins.toJSON (startup (secret: toString secret.path)))
        (builtins.toJSON {
          inherit twilio;
          max_connections = cfg.listener.max_connections or null;
          require_proxy_protocol = proxied cfg.listener;
        })
      ];
      serviceConfig = {
        Type = "exec";
        MemoryDenyWriteExecute = false;
        User = instance;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        RuntimeDirectory = [instance];
        SupplementaryGroups = groups;
        ExecStartPre = [
          # kumod starts monitoring disk space before opening each spool.
          "${lib.getExe' pkgs.coreutils "mkdir"} -p \${STATE_DIRECTORY}/spool/data \${STATE_DIRECTORY}/spool/meta"
          "${lib.getExe' pkgs.coreutils "cp"} --force ${config.configData."idr.json".path} ${pinned}"
        ];
        # A reload before kumod listens leaves the new epoch to its config
        # monitor, which starts with one.
        ExecReload = [
          "${lib.getExe' pkgs.coreutils "cp"} --force ${config.configData."idr.json".path} ${pinned}.new"
          "${lib.getExe' pkgs.coreutils "mv"} --force ${pinned}.new ${pinned}"
          # Nushell's http commands do not take an IPv6 address as host.
          "-${lib.getExe pkgs.curl} --fail --silent --show-error --max-time 10 --request POST http://[::1]:${toString adminPort}/api/admin/bump-config-epoch"
        ];
        AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        LimitNOFILE = 65536;
        Restart = "always";
        RestartSec = 2;
        # kumod finishes its sessions and saves what it holds, as upstream's
        # unit allows.
        TimeoutStopSec = 300;
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
      };
    };

    systemd.services =
      lib.optionalAttrs cfg.tsa.enable {
        tsa = {
          description = "KumoMTA traffic shaping automation of ${unit}";
          unitConfig.StopWhenUnneeded = lib.mkIf (!mesh.enable) true;
          environment = {
            IDR_KUMOMTA_CONFIG = config.configData."idr.json".path;
            LUA_PATH = luaPath;
          };
          serviceConfig = {
            MemoryDenyWriteExecute = false;
            ExecStart = "${lib.getExe' cfg.package "tsa-daemon"} --policy ${./policy}/tsa.lua";
            StateDirectory = "${instance}-tsa";
            StateDirectoryMode = "0700";
            Restart = "always";
            RestartSec = 2;
          };
        };
      }
      // lib.optionalAttrs (cfg.logRetentionDays != null) {
        logs = {
          description = "Remove old logs of KumoMTA ${unit}";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${retention} /var/lib/${instance}/logs ${toString cfg.logRetentionDays}";
            # kumod's user, with its state directory.
            User = instance;
            StateDirectory = instance;
            StateDirectoryMode = "0700";
            PrivateNetwork = true;
          };
        };
      };

    systemd.timers = lib.optionalAttrs (cfg.logRetentionDays != null) {
      logs = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "daily";
          Persistent = true;
          RandomizedDelaySec = "1h";
        };
      };
    };
  };
}
