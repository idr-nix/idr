# What evaluation alone shows of coturn gateways: the ports that they publish
# and open, the peers that mesh relays may reach, and the settings that the
# module refuses.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    secret = name: {
      path = "/run/secrets/${name}";
      group = "root";
      reloadTarget = "secrets.target";
      restartTarget = "secrets.target";
    };
    evaluateWith = modules: services:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
              idr.mesh.etcd.main = {
                ipv6Prefix = "fd5a:1c3e:9b27";
                endpoint = "http://localhost:2379";
              };
              system.services = services;
            }
          ]
          ++ modules;
      })
      .config;
    evaluate = evaluateWith [];
    gateway = settings: {
      imports = [top.self.modules.service.coturn];
      idr.mesh.id = "444444444444";
      idr.coturn = settings;
    };
    failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) (config.assertions ++ lib.concatMap (service: service.assertions or []) (lib.attrValues config.system.services)));
    missingRelay = settings:
      lib.any (lib.hasInfix "Set idr.coturn.relay to") (failed (evaluate {
        turn = gateway ({settings.no-auth = true;} // settings);
      }));
    stun = (evaluate {turn = gateway {settings.stun-only = true;};}).system.services.turn;
    internet =
      (evaluate {
        turn = gateway {
          relay = "internet";
          public.sources = ["203.0.113.0/24"];
          settings = {
            realm = "turn.example.com";
            use-auth-secret = true;
            static-auth-secret = secret "rest";
            cert = secret "tls";
            pkey = secret "tls";
            min-port = 50000;
            max-port = 50999;
          };
        };
      })
      .system
      .services
      .turn;
    meshGateway = evaluate {
      media = {
        imports = [top.self.modules.service.mesh];
        idr.mesh = {
          id = "555555555555";
          peers."444444444444".psk = secret "psk";
        };
        process.argv = ["/bin/true"];
      };
      turn = gateway {
        relay = "mesh";
        relayTo = ["555555555555"];
        public.enable = false;
        public.sources = top.idr-lib.allNetworks;
        settings = {
          realm = "turn.example.com";
          lt-cred-mech = true;
          no-tcp-relay = true;
        };
        database.users."turn.example.com".alice = secret "alice";
      };
    };
    turn = meshGateway.system.services.turn;
    withoutMesh = settings:
      evaluate {
        turn = {
          imports = [top.self.modules.service.coturn];
          idr.mesh.enable = false;
          idr.coturn = {settings.no-auth = true;} // settings;
        };
      };
    privateGateway = settings: (evaluate {turn = gateway ({settings.no-auth = true;} // settings);}).system.services.turn;
    noSources = privateGateway {
      relay = "mesh";
      public.sources = [];
    };
    mixed = privateGateway {
      relay = "mesh";
      privateAddresses = ["10.80.0.10"];
      public.sources = ["203.0.113.0/24"];
    };
    missingSources = failed (evaluate {
      turn = gateway {
        relay = "mesh";
        public.enable = true;
        settings.no-auth = true;
      };
    });
    private = privateGateway {
      relay = "private";
      privateAddresses = ["10.80.0.10" "fdad:40::10"];
      privatePeers = ["10.81.2.0/24" "fdad:41::42"];
      settings = {
        realm = "turn.example.com";
        lt-cred-mech = true;
        no-tcp-relay = true;
      };
    };
    onlyListener = privateGateway {
      relay = "mesh";
      privateAddresses = ["10.80.0.10"];
    };
    onlyRelay = privateGateway {
      relay = "private";
      privateAddresses = ["fdad:40::10"];
      privatePeers = ["fdad:41::/64"];
      privateListeners = false;
    };
    refusing = failed (evaluate {
      turn = gateway {
        relay = "internet";
        relayTo = ["555555555555"];
        settings = {
          realm = "turn.example.com";
          use-auth-secret = true;
          user = "alice:secret";
          external-ip = "192.0.2.1";
          relay-ip = "192.0.2.1";
        };
      };
    });
    userdb = settings:
      (evaluate {
        turn = gateway {
          relay = "internet";
          inherit settings;
          userdbPassword = secret "postgres";
        };
      })
      .system
      .services
      .turn;
    withPassword = userdb {
      realm = "turn.example.com";
      lt-cred-mech = true;
      psql-userdb = "host=db.example.com dbname=coturn user=coturn";
    };
    overlap = allow:
      failed (evaluate {
        turn = gateway {
          relay = "internet";
          settings = {
            listening-port = 443;
            min-port = 443;
            max-port = 444;
            no-udp = true;
            no-auth = true;
            no-tcp-relay = allow;
          };
        };
      });
    # A machine with a collector, which checks the gateway's alerts while it
    # is built.
    collecting = evaluateWith [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})] {
      turn = gateway {
        relay = "internet";
        settings.no-auth = true;
      };
    };
    data = builtins.fromJSON (builtins.unsafeDiscardStringContext turn.configData."coturn.json".text);
    # A certificate that an application of the machine renews.
    withCertificate = path:
      evaluate {
        turn = {config, ...}: {
          imports = [
            (gateway {
              relay = "internet";
              settings = {
                no-auth = true;
                cert = config.idr.secrets.renewed;
                pkey = config.idr.secrets.renewed;
              };
            })
          ];
          idr.network.links.physical.publish.coturn-relay-udp.sources = ["198.51.100.0/24"];
          idr.secrets.renewed.path = path;
        };
      };
    renewedMachine = withCertificate "/var/lib/acme/turn/full.pem";
    renewed = renewedMachine.system.services.turn;
    renewedData = builtins.fromJSON (builtins.unsafeDiscardStringContext renewed.configData."coturn.json".text);
    plainFile = failed (evaluate {
      turn = gateway {
        relay = "internet";
        settings = {
          no-auth = true;
          cert = "/var/lib/acme/turn/full.pem";
          pkey = secret "tls";
        };
      };
    });
    auth = settings:
      (evaluate {
        turn = gateway {
          relay = "internet";
          inherit settings;
        };
      }).system.services.turn;
    rejectsAuth = fragment: settings:
      lib.any (entry: !entry.assertion && lib.hasInfix fragment entry.message) (auth settings).assertions;
    enables = flag: settings: let
      service = auth settings;
      rendered = builtins.fromJSON (builtins.unsafeDiscardStringContext service.configData."coturn.json".text);
    in
      lib.all (entry: entry.assertion) service.assertions && lib.elem {key = flag;} rendered.settings;
    tokens = failed (evaluate {
      turn = gateway {
        relay = "internet";
        settings = {
          realm = "turn.example.com";
          oauth = true;
          no-auth = true;
          prometheus-path = "/other";
        };
      };
    });
    realmPeers = settings:
      failed (evaluate {
        turn = gateway {
          relay = "private";
          privateAddresses = ["10.80.0.10"];
          privatePeers = ["10.81.2.0/24"];
          settings = {no-auth = true;} // settings;
          database = {
            allowedPeerIps."turn.example.com" = ["10.81.2.1"];
            deniedPeerIps."turn.example.com" = ["10.81.2.2"];
          };
        };
      });
    invalidPrivate = failed (evaluate {
      turn = gateway {
        relay = "private";
        privateAddresses = ["10.80.0.10"];
        privatePeers = ["fdad:41::/64"];
        settings = {
          no-auth = true;
        };
      };
    });
  in {
    checks.coturn-evaluation = assert lib.assertMsg (missingRelay {}
      && missingRelay {public.sources = top.idr-lib.allNetworks;}
      && missingRelay {
        privateAddresses = ["10.80.0.10"];
        privatePeers = ["10.81.2.0/24"];
      }) "Every TURN gateway needs an explicit relay mode, including one with private addresses.";
    assert lib.assertMsg (lib.all (fragment: lib.any (lib.hasInfix fragment) (failed (withoutMesh {relay = "internet";}))) ["needs a private network namespace" "needs idr.mesh.enable"]) "A gateway without the mesh needs a namespace of its own and a relay mode that works there.";
    assert lib.assertMsg (stun.idr.network.published == [] && stun.idr.network.dns.upstream == null && stun.idr.network.links.physical.routes == {}) "STUN alone needs no relay ports or internet access.";
    assert lib.assertMsg (lib.attrNames renewed.idr.network.links.physical.publish == ["coturn-relay-tcp" "coturn-relay-udp"]) "An internet relay publishes its relay ports even with mesh-only listeners.";
    assert lib.assertMsg (renewed.idr.network.links.physical.publish.coturn-relay-udp.sources
      == ["198.51.100.0/24"]
      && renewed.idr.network.links.physical.publish.coturn-relay-tcp.sources == top.idr-lib.allNetworks) "Restricting UDP relay sources leaves TCP peers unchanged.";
    assert lib.assertMsg (lib.sort lib.lessThan (map (entry: "${entry.proto}/${toString (
          if lib.isInt entry.port
          then entry.port
          else entry.port.from
        )}/${lib.concatStringsSep "," entry.sources}")
        (lib.attrValues internet.idr.network.links.physical.publish))
      == [
        "tcp/3478/203.0.113.0/24"
        "tcp/50000/0.0.0.0/0,::/0"
        "tcp/5349/203.0.113.0/24"
        "udp/3478/203.0.113.0/24"
        "udp/50000/0.0.0.0/0,::/0"
      ]) "An internet gateway publishes its listeners, TLS without DTLS, to their sources, and its relay ports to any.";
    assert lib.assertMsg (internet.idr.network.dns.upstream == "physical" && lib.all (entry: entry.port.from == 1024) (top.idr-lib.enabledValues internet.idr.network.links.physical.routes)) "An internet gateway's relays reach the internet from port 1024 up.";
    assert lib.assertMsg (lib.elem "192.168.0.0-192.168.255.255" internet.idr.coturn.settings.denied-peer-ip) "An internet gateway denies private peers by default.";
    assert lib.assertMsg (!(lib.any (lib.hasInfix "distinct on the same transport") (overlap true)) && lib.any (lib.hasInfix "distinct on the same transport") (overlap false)) "A TCP listener overlaps only a TCP relay.";
    assert lib.assertMsg (!data.public && turn.idr.network.links.physical.publish == {} && (turn.idr.network.links.physical.routes or {}) == {}) "Explicitly disabling public listeners overrides the source list.";
    assert lib.assertMsg (!renewed.idr.coturn.public.enable && !noSources.idr.coturn.public.enable && noSources.idr.network.published == [] && noSources.idr.network.links.physical.routes == {} && noSources.idr.network.dns.upstream == null) "Omitted or empty sources leave public listeners disabled.";
    assert lib.assertMsg (mixed.idr.coturn.privateListeners && mixed.idr.coturn.public.enable && mixed.idr.network.links.physical.publish.coturn-udp.sources == ["203.0.113.0/24"]) "Public and private listeners can run together.";
    assert lib.assertMsg (lib.any (lib.hasInfix "idr.coturn.public.enable requires") missingSources) "Enabling public listeners requires a source.";
    assert lib.assertMsg (private.idr.coturn.relay == "private" && private.idr.network.links.physical.publish == {} && (private.idr.network.links.physical.routes or {}) == {}) "The private gateway binds its attachment without publishing on the host.";
    assert lib.assertMsg (private.idr.coturn.settings.allowed-peer-ip == ["10.81.2.0-10.81.2.255" "fdad:41:0:0:0:0:0:42-fdad:41:0:0:0:0:0:42"]) "Private peers include the entire IPv4 CIDR and the single permitted IPv6 endpoint.";
    assert lib.assertMsg (map (entry: entry.port) onlyListener.idr.coturn.ipsecRules.inbound == [3478 3478]) "A private listener with mesh relays opens only listener ports on its attachment.";
    assert lib.assertMsg (lib.all (entry:
        entry.port
        == {
          from = 20000;
          to = 29999;
        })
      onlyRelay.idr.coturn.ipsecRules.inbound
      && lib.length onlyRelay.idr.coturn.ipsecRules.inbound == 2
      && onlyRelay.idr.coturn.settings.allocation-default-address-family == "ipv6") "A private IPv6 relay with mesh-only listeners opens its relay range on the attachment.";
    assert lib.assertMsg (lib.length private.idr.coturn.ipsecRules.inbound == 3 && lib.length private.idr.coturn.ipsecRules.outboundLocal == 2 && lib.all (entry: entry.proto == "udp") private.idr.coturn.ipsecRules.outboundLocal && private.idr.coturn.ipsecRules.outbound == []) "A private UDP relay permits outbound traffic from its own listener and relay range.";
    assert lib.assertMsg (lib.any (lib.hasInfix "Each family") invalidPrivate) "The private relay refuses unavailable address families.";
    assert lib.assertMsg (
      lib.all (fragment: lib.any (lib.hasInfix fragment) (realmPeers {})) ["cannot limit a realm" "deniedPeerIps cannot take effect"]
      && !(lib.any (lib.hasInfix "allowedPeerIps cannot") (realmPeers {allowed-peer-ip = [];}))
    ) "A private relay refuses realm peers that its own peer lists make ineffective: ${builtins.toJSON (realmPeers {})}";
    assert lib.assertMsg (turn.idr.coturn.settings.allowed-peer-ip == ["fd5a:1c3e:9b27:5555:5555:5555::-fd5a:1c3e:9b27:5555:5555:5555:ffff:ffff"]) "A mesh gateway allows the ranges of relayTo.";
    assert lib.assertMsg (turn.idr.mesh.peers."555555555555".activeInbound
      == [
        {
          proto = "udp";
          port = {
            from = 20000;
            to = 29999;
          };
        }
      ]) "relayTo peers reach the UDP relay ports, and only these without TCP relays.";
    assert lib.assertMsg (data.database.users
      == [
        {
          realm = "turn.example.com";
          name = "alice";
          secret = "s-${builtins.substring 0 16 (builtins.hashString "sha256" "/run/secrets/alice")}";
        }
      ]) "Database users reach the supervisor by their secret's name.";
    assert lib.assertMsg (lib.hasInfix "/run/secrets/alice" turn.configData.secrets.text) "Root copies the secrets of the database.";
    assert lib.assertMsg (lib.hasInfix "/svc-turn--coturn-psql-userdb " withPassword.configData.secrets.text && !lib.hasInfix "db.example.com" withPassword.configData."coturn.json".text) "With userdbPassword, the machine generates the PostgreSQL connection string as a secret.";
    assert lib.assertMsg (lib.any (entry: !entry.assertion && lib.hasInfix "userdbPassword needs" entry.message) (userdb {realm = "turn.example.com";}).assertions) "userdbPassword needs settings.psql-userdb.";
    assert lib.assertMsg (
      renewedMachine.systemd.paths.turn-renewal.pathConfig.PathChanged
      == ["/var/lib/acme/turn/full.pem"]
      && lib.hasInfix "/var/lib/acme/turn/full.pem " renewed.configData.secrets.text
      && lib.all (entry: entry ? secretFile) (lib.filter (entry: lib.elem entry.key ["cert" "pkey"]) renewedData.settings)
    ) "The gateway stages a machine file on deployment and watches it for renewal.";
    assert lib.assertMsg (lib.any (lib.hasInfix "secret paths without spaces") (failed (withCertificate "/var/lib/acme/turn/full chain.pem"))) "The gateway must reject spaces in a staged certificate path.";
    assert lib.assertMsg (lib.any (lib.hasInfix "must give cert as secret references") plainFile) "The module refuses a file setting written as a path: ${builtins.toJSON plainFile}";
    assert lib.assertMsg (lib.all (rejectsAuth "relays for anyone") [
      {}
      {user = [(lib.mkIf false (secret "alice"))];}
      {static-auth-secret = [];}
      {
        user = false;
        static-auth-secret = false;
      }
    ]) "Empty or disabled credentials must not enable anonymous TURN.";
    assert lib.assertMsg (lib.all (rejectsAuth "needs a nonempty value") [
      {user = true;}
      {static-auth-secret = [(secret "rest") " "];}
    ]) "A flag or a blank value cannot serve as a credential.";
    assert lib.assertMsg (enables "lt-cred-mech" (lib.mkMerge [
      {
        user = [];
        static-auth-secret = [];
      }
      {user = [(secret "alice")];}
    ])) "A user supplied by another module enables long-term authentication.";
    assert lib.assertMsg (enables "use-auth-secret" {
      realm = "turn.example.com";
      user = [];
      static-auth-secret = secret "rest";
    }) "A static secret enables REST authentication even with an empty user list.";
    assert lib.assertMsg (lib.all (flag:
      enables flag {
        realm = "turn.example.com";
        ${flag} = true;
        user = [];
        static-auth-secret = [];
      }) ["lt-cred-mech" "use-auth-secret" "no-auth" "stun-only"]) "An explicit authentication mode needs no static credentials.";
    assert lib.assertMsg (lib.all (fragment: lib.any (lib.hasInfix fragment) tokens) ["oauth needs lt-cred-mech" "prometheus-path"]) "The module refuses oauth without lt-cred-mech, and another Prometheus path: ${builtins.toJSON tokens}";
    assert lib.assertMsg (lib.all (fragment: lib.any (lib.hasInfix fragment) refusing) ["relay-ip, external-ip" "checks only TURN REST API credentials" "relayTo needs relay = \"mesh\"" "must be a peer"]) "The module refuses settings that it owns, users with use-auth-secret, and relayTo without mesh mode or peers: ${builtins.toJSON refusing}";
      pkgs.runCommand "coturn-evaluation" {
        alerts = lib.findFirst (check: check.name == "idr-telemetry-alerts-promql") (throw "A machine that collects must check the TURN gateway's alerts.") collecting.system.checks;
      } "touch $out";
  };
}
