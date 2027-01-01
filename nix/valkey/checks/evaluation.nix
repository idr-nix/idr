# What evaluation alone shows of Valkey services: the declaration that the
# units' program reads, the ports that applications and members reach, what
# an application's service gets from a client's module, and what the module
# refuses.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    secret = name: {
      path = "/run/secrets/${name}";
      group = "keys_${name}";
      reloadTarget = "${name}-reload.target";
      restartTarget = "${name}-restart.target";
    };
    # A source, which an application's machine can provide too.
    value = text: {
      exec = "printf %s ${text}";
      secrets = {};
    };
    machine = services:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
        specialArgs = {inherit (top) inputs;};
        modules = [
          {
            imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;};
            idr.mesh.enable = true;
            idr.mesh.etcd.main = {
              username = "mesh";
              password = secret "mesh-password";
              ipv6Prefix = "fd5a:1c3e:9b27";
              endpoint = "http://localhost:2379";
            };
            system.services = services;
          }
        ];
      })
      .config;
    evaluate = services: (machine services).system.services;
    id = "444444444444";
    shopId = "555555555555";
    orders = valkey: {
      imports = [top.self.modules.service.valkey];
      idr.mesh.id = id;
      idr.valkey = valkey;
    };
    shop = {
      meshId = shopId;
      psk = value "psk";
      passwords = [(value "one") (value "two")];
    };
    sentinel.enable = true;
    members = valkey: {
      imports = [(orders ({memberPasswords = [(secret "idr")];} // valkey))];
      idr.mesh.peers.${id}.psk = secret "members";
    };
    declaration = service: builtins.fromJSON (builtins.unsafeDiscardStringContext service.configData."valkey.json".source.declaration);
    failed = service: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) service.assertions);
    refuses = service: texts: lib.all (text: lib.any (lib.hasInfix text) (failed service)) texts;
    typeError = service: !(builtins.tryEval (builtins.deepSeq (declaration service) null)).success;

    standaloneMachine = settings:
      machine {
        orders = orders {
          settings =
            {
              save = [[3600 1] [300 100]];
              appendonly = true;
              maxmemory-policy = "noeviction";
              notify-keyspace-events = null;
              tls-port = 6380;
              tls-cert-file = secret "cert";
              tls-ca-cert-file = secret "ca";
              masterauth = secret "upstream";
              rename-command = ["FLUSHALL" ""];
              "json.max-document-size" = 1024;
            }
            // settings;
          clients.shop = shop;
        };
      };
    standalone = (standaloneMachine {}).system.services.orders;
    passwordless = {
      "no clients" = machine {orders = orders {};};
      "certificate identities only" = machine {
        orders = orders {
          settings = {
            tls-port = 6380;
            tls-cert-file = secret "cert";
            tls-key-file = secret "key";
            tls-ca-cert-file = secret "ca";
            tls-auth-clients-user = "URI";
          };
          users."urn:idr:group:analysts".rules = ["on" "~orders:*" "+@read"];
        };
      };
    };
    # A client's password that the same service declares as a secret.
    ownPassword = machine {
      orders = {config, ...}: {
        imports = [(orders {clients.shop = shop // {passwords = [config.idr.secrets.first];};})];
        idr.secrets.first = value "one";
      };
    };
    gathered = "svc-orders--idr-valkey-passwords";
    # Each place where the gathered passwords show.
    gathersPasswords = config: let
      group = top.idr-lib.secretGroup gathered;
    in [
      (config.systemd.targets ? "op-key-${gathered}-reload")
      (lib.elem "op-key-${gathered}-reload.target" config.systemd.targets.idr-secrets-for-orders.wants)
      (lib.any (entry: entry.name == group) config.idr.privateGroups)
      (lib.elem group config.systemd.services.orders.serviceConfig.SupplementaryGroups)
      ((declaration config.system.services.orders).passwords == "/run/idr-secrets/${gathered}")
    ];
    triggers = settings: {inherit ((standaloneMachine settings).systemd.services.orders) restartTriggers reloadTriggers;};
    replicated =
      (evaluate {
        orders = members {
          inherit sentinel;
          clients.shop = shop // {rules = ["on" "~orders:*" "+@all" "#${builtins.hashString "sha256" "x"}"];};
        };
      }).orders;
    applicationMachine = settings:
      machine {
        shop = {
          imports = [top.self.modules.service.mesh replicated.idr.valkey.clients.shop.module];
          idr.mesh.id = shopId;
          idr.valkey-client.shop = settings;
          process.argv = ["/bin/shop"];
        };
      };
    restarting = applicationMachine {};
    reloading = applicationMachine {onChange = "reload";};
    application = restarting.system.services.shop;
    proxiedMachine = applicationMachine {primaryProxy.enable = true;};
    proxied = proxiedMachine.system.services.shop;
    proxy = proxied.idr.valkey-client.shop.primaryProxy;
    localApplication = password: let
      services = evaluate {
        orders = {
          imports = [top.self.modules.service.valkey];
          idr.network.join = "orders";
          idr.valkey.clients.shop.passwords = [(secret password)];
        };
        shop = {
          imports = [top.self.modules.service.mesh services.orders.idr.valkey.clients.shop.module];
          idr.network.join = "orders";
          idr.valkey-client.shop.onChange = "reload";
          process.argv = ["/bin/shop"];
        };
      };
    in
      services.shop;
    automatic =
      (evaluate {
        orders = {
          imports = [
            (members {
              cluster = {
                enable = true;
                replicasPerShard = 1;
              };
            })
          ];
          idr.dataDirs.default.path = "/persist/orders";
        };
      }).orders;
    clustered =
      (evaluate {
        orders = members {
          cluster = {
            enable = true;
            shards = {
              a = 2;
              b = 2;
              c = 2;
            };
            shard = "c";
            primary = true;
          };
          clients.shop = shop;
        };
      }).orders;
    arbiter = (evaluate {orders = members {sentinel = sentinel // {arbiter = true;};};}).orders;
    custom =
      (evaluate {
        orders = orders {
          exporter.flags = {
            namespace = "orders";
            "web.telemetry-path" = "/stats";
          };
        };
      }).orders.idr.telemetry;
    disabled = (evaluate {orders = orders {exporter.enable = false;};}).orders.idr.telemetry;
    given = lib.listToAttrs (map (directive: lib.nameValuePair directive.name directive.arguments) (declaration standalone).directives);
    client = application.idr.valkey-client.shop;
    startup =
      (machine {
        orders = members {inherit sentinel;};
        published = {
          imports = [(members {inherit sentinel;})];
          idr.network.links.root.publish.server = {
            port = 6379;
            proto = "tcp";
            sources = ["192.0.2.1"];
          };
        };
      }).systemd.services;
    ports = service: peer: lib.sort lib.lessThan (map (entry: entry.port) service.idr.mesh.peers.${peer}.activeInbound);
    # A service named as a role names it, with the role's ID.
    named = (machine {"orders-0a1b2c3d4e5f" = orders {clients.shop = shop;};}).systemd.services;
    exporterUser = named."orders-0a1b2c3d4e5f-exporter".serviceConfig.User;
  in {
    checks.valkey-evaluation = assert lib.assertMsg (named."orders-0a1b2c3d4e5f".serviceConfig.User == "valkey-orders-0a1b2c3d4e5f") "A unit's user has the unit's name while that fits a user's 31 characters.";
    assert lib.assertMsg (builtins.match "redis-exporter-orders-[0-9a-f]{8}" exporterUser != null) "A longer name keeps the start of the unit's name, with a hash of the whole: ${exporterUser}.";
    # IDR keeps publication ordered after its receiver is ready.
    assert lib.elem "multi-user.target" startup.orders.wantedBy;
    assert (startup.orders.serviceConfig.ExecStartPost or []) == [];
    assert lib.elem "published.service" startup.idr-network-commit.after;
    assert lib.any (lib.hasInfix " wait /run/idr-mesh-readiness/published/") startup.published.serviceConfig.ExecStartPost;
    # Settings become lines of arguments; a secret gives a file's path or
    # its content; the module's defaults apply.
    assert lib.assertMsg (map (directive: directive.arguments) (lib.filter (directive: directive.name == "save") (declaration standalone).directives)
      == [[{text = "3600";} {text = "1";}] [{text = "300";} {text = "100";}]]) "save renders a line each.";
    assert lib.assertMsg (given.appendonly == [{text = "yes";}] && given.protected-mode == [{text = "no";}] && given.tls-auto-reload-interval == [{text = "60";}] && !(given ? notify-keyspace-events)) "Booleans, null and the module's defaults.";
    assert lib.assertMsg (given.tls-cert-file == [{path = "/run/secrets/cert";}] && given.masterauth == [{content = "/run/secrets/upstream";}]) "A secret gives its path to a -file directive, its content otherwise.";
    assert lib.assertMsg ((declaration standalone).persistence.appendonly && (declaration standalone).sentinel == null) "Standalone persistence.";
    assert lib.assertMsg ((declaration standalone).clients.shop.rules == ["on" "~*" "&*" "+@all"] && (declaration standalone).clients.shop.passwords == ["0" "1"]) "A client's default rules are Valkey's default user's, with every password.";
    # Applications reach the ports that the settings give; members each
    # other's server and Sentinel.
    assert lib.assertMsg (ports standalone shopId == [6379 6380] && !(standalone.idr.mesh.peers ? ${id}) && standalone.idr.mesh.units == ["exporter"] && !standalone.idr.mesh.rolling.enable) "A standalone service opens its ports to its clients only.";
    assert lib.assertMsg (ports replicated shopId == [6379 26379] && ports replicated id == [6379 26379] && replicated.idr.mesh.units == ["sentinel" "exporter" "sentinel-exporter"] && replicated.idr.mesh.rolling.enable) "With Sentinel, clients reach the Sentinels, and members each other.";
    assert lib.assertMsg ((declaration replicated).sentinel.quorum == 2 && (declaration replicated).members == ["2"]) "Sentinel's defaults.";
    assert lib.attrNames standalone.idr.telemetry.metrics == ["valkey"];
    assert lib.attrNames replicated.idr.telemetry.metrics == ["valkey" "valkey-sentinel"];
    assert lib.attrNames arbiter.idr.telemetry.metrics == ["valkey-sentinel"];
    assert replicated.idr.telemetry.alerts.idr-valkey.rules ? IdrValkeyNoQuorum;
    assert failed automatic == [];
    assert automatic.idr.mesh.instanceName.generate && lib.elem "valkey-shards" automatic.idr.mesh.shared;
    assert (declaration automatic).automatic.width == 2;
    assert (declaration automatic).automatic.rebalance && lib.elem "valkey-rebalance" automatic.idr.mesh.leases;
    assert !(lib.elem "valkey-rebalance" clustered.idr.mesh.leases);
    assert refuses
    (evaluate {
      orders = members {
        cluster = {
          enable = true;
          replicasPerShard = 1;
          shard = "a";
        };
      };
    }).orders ["assigns members automatically" "persistent idr.dataDirs"];
    assert clustered.idr.telemetry.alerts.idr-valkey.rules ? IdrValkeyClusterDown;
    assert custom.metrics.valkey.tcp.path == "/stats" && lib.hasPrefix "orders_rdb_last_bgsave_status" custom.alerts.idr-valkey.rules.IdrValkeySnapshotFailed.expr;
    assert disabled.metrics == {} && disabled.alerts == {};
    # A cluster's members reach each other's bus, which clients do not; a
    # shard's share of the slots; a stopping primary hands its shard over.
    assert lib.assertMsg (ports clustered shopId == [6379] && ports clustered id == [6379 16379] && clustered.idr.mesh.units == ["join" "exporter"] && clustered.idr.mesh.rolling.enable) "A cluster opens its bus to its members only.";
    assert lib.assertMsg (
      (declaration clustered).cluster
      == {
        shard = "c";
        primary = true;
        busPort = 16379;
        shards = {
          a = 2;
          b = 2;
          c = 2;
        };
        share = [10922 16383];
      }
      && lib.elem {
        name = "shutdown-on-sigterm";
        arguments = [{text = "failover";}];
      }
      (declaration clustered).directives
    ) "A cluster member's declaration.";
    assert lib.assertMsg (let
      passwords = lib.findFirst (secret: secret.path == (declaration replicated).passwords) null replicated.idr.secrets-used;
    in
      passwords != null && lib.attrNames passwords.source.secrets == ["VALKEY_PASSWORD_0" "VALKEY_PASSWORD_1" "VALKEY_PASSWORD_2"] && replicated.idr.secrets-reloads == [passwords.reloadTarget]) "Passwords are gathered in one secret, which applies by reload.";
    assert lib.assertMsg (lib.all lib.id (gathersPasswords (standaloneMachine {}))) "A client's passwords reach the service and the machine.";
    assert lib.assertMsg (lib.all lib.id (gathersPasswords ownPassword)
      && lib.elem ownPassword.system.services.orders.idr.secrets.first.reloadTarget ownPassword.systemd.targets."op-key-${gathered}-reload".after) "A client's password can be a secret of the service itself, whose changes reach the gathered passwords.";
    assert lib.all (case: lib.assertMsg (!(lib.any lib.id (gathersPasswords passwordless.${case})) && (declaration passwordless.${case}.system.services.orders).passwords == null) "Without passwords, nothing of their secret is declared: ${case}.") (lib.attrNames passwordless);
    # A new value of a directive that Valkey changes while it runs reloads
    # the server; others restart it.
    assert lib.assertMsg (lib.sort lib.lessThan (declaration standalone).live == ["masterauth" "maxmemory-policy" "protected-mode" "save" "tls-auto-reload-interval" "tls-ca-cert-file" "tls-cert-file"]) "The live directives.";
    assert lib.assertMsg (let
      changed = {maxmemory-policy = "allkeys-lru";};
    in
      (triggers changed).restartTriggers == (triggers {}).restartTriggers && (triggers changed).reloadTriggers != (triggers {}).reloadTriggers) "A live value reloads.";
    assert lib.assertMsg (lib.all (settings: (triggers settings).restartTriggers != (triggers {}).restartTriggers) [{databases = 4;} {"json.max-document-size" = 2048;} {maxmemory = "1gb";} {tls-port = 6381;}]) "Directives that Valkey reads at its start, and a directive added, restart.";
    assert lib.assertMsg (standalone.idr.secrets-restarts == ["ca-restart.target"] && lib.all (target: lib.elem target standalone.idr.secrets-reloads) ["cert-reload.target" "upstream-reload.target"]) "A secret's content in a live directive and a certificate reload; a secret's other file restarts.";
    assert lib.assertMsg (!client.primaryProxy.enable && proxy.port == null && proxy.localPassword == null && lib.hasSuffix "/valkey.sock" proxy.socketPath) "The proxy is opt-in and defaults to a Unix socket without local authentication.";
    assert lib.assertMsg (!(lib.elem proxied.idr.secrets.valkey-shop.group proxiedMachine.systemd.services.shop.serviceConfig.SupplementaryGroups) && !(lib.elem proxied.idr.secrets.valkey-shop.restartTarget proxied.idr.secrets-restarts)) "Only the proxy uses the upstream login, without restarting the application on rotation.";
    # The application gets its peer, its password and where to connect.
    assert lib.assertMsg (
      client.host
      == "${id}.mesh"
      && client.port == 6379
      && client.tlsPort == null
      && client.sentinel
      == {
        port = 26379;
        primaryName = "valkey";
      }
      && !client.cluster
      && client.user == "shop"
      && client.password.path == application.idr.secrets.valkey-shop.path
    ) "The client's options.";
    assert lib.assertMsg (application.idr.mesh.peers.${id}.psk ? source && application.idr.secrets.valkey-shop.source.exec == "printf %s one") "The application peers with the PSK's source, and provides the first password.";
    assert lib.assertMsg (lib.elem application.idr.secrets.valkey-shop.restartTarget application.idr.secrets-restarts && application.idr.secrets-reloads == null && lib.elem application.idr.secrets.valkey-shop.group restarting.systemd.services.shop.serviceConfig.SupplementaryGroups) "The application's main unit reads the password and restarts for it.";
    assert lib.assertMsg (let
      inherit (reloading.system.services.shop) idr;
    in
      idr.secrets-restarts == [] && idr.secrets-reloads == [idr.secrets.valkey-shop.reloadTarget] && lib.elem idr.secrets.valkey-shop.group reloading.systemd.services.shop.serviceConfig.SupplementaryGroups) "With onChange = reload, the main unit reads the password and reloads for it instead.";
    assert lib.assertMsg (let
      file = service: {inherit (service.idr.valkey-client.shop.password) path group reloadTarget;};
      one = localApplication "one";
    in
      file one == file (localApplication "two") && one.idr.secrets-restarts == [] && failed one == []) "A local application that reloads keeps its file and group when another password comes first.";
    assert lib.assertMsg (failed standalone == [] && failed replicated == [] && failed clustered == [] && failed application == []) "Nothing refused: ${builtins.toJSON (failed standalone ++ failed replicated ++ failed clustered ++ failed application)}";
    # Refusals.
    assert lib.assertMsg (refuses
      (evaluate {
        orders = orders {
          settings = {
            dir = "/srv";
            requirepass = "x";
            user = "x on";
            rename-command = [["CONFIG" ""] ["KEYS" ""]];
            port = "6380";
            dbfilename = ["orders.rdb"];
            Port = 1;
          };
          clients.idr = {
            meshId = shopId;
            psk = secret "psk";
          };
          exporter.flags."redis.addr" = "redis://[::1]:6380";
        };
      })
        .orders ["sets what the module sets: dir, requirepass, user, exporter.flags.redis.addr." "renames config," "single literal value" "are integers" "named in lower case, by a word or a module" "not idr, idr-local or idr-metrics"]) "Owned directives and flags, renamed commands, ports, names.";
    assert lib.assertMsg (refuses
      (evaluate {
        orders = orders {
          sentinel = sentinel // {settings."sentinel announce-ip" = "::1";};
          settings = {
            port = 0;
            masterauth = "x";
            tls-replication = true;
            cluster-enabled = true;
          };
        };
      })
        .orders ["needs, with Sentinel or a cluster, idr.mesh.peers.${id}.psk" "sets what the module sets: cluster-enabled, masterauth." "must not be 0" "port, which tls-replication, sentinel announce-ip would change" "exporter of service orders connects to the plaintext port"]) "Sentinel's own refusals, and the exporter's.";
    assert lib.assertMsg (refuses
      (evaluate {
        orders = members {
          sentinel.enable = true;
          cluster = {
            enable = true;
            shards = {a = 1;};
            shard = "b";
          };
          settings = {
            port = 60000;
            replicaof = "x 1";
            tls-cluster = true;
          };
        };
      })
        .orders ["exclude each other" "sets what the module sets: replicaof." "the cluster bus on ports of their own" "which tls-cluster would change" "shard is one of them"]) "A cluster's refusals.";
    assert lib.assertMsg (typeError (evaluate {orders = orders {clients.shop = shop // {rules = ["on" ">secret"];};};}).orders) "A password in clear in rules.";
    assert lib.assertMsg (refuses
      (evaluate {
        shop = {
          imports = [top.self.modules.service.mesh (evaluate {orders = orders {clients.shop = shop // {passwords = [(secret "local")];};};}).orders.idr.valkey.clients.shop.module];
          idr.mesh.id = "666666666666";
          process.argv = ["/bin/shop"];
        };
      })
        .shop ["is for the service ${shopId}" "carries its source"]) "A client's module needs its service and the password's source.";
      pkgs.runCommand "valkey-evaluation" {} "touch $out";
  };
}
