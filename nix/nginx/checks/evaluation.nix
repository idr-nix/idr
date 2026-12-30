top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    inherit (top.self.modules.service) nginx nginx-gateways;
    inherit (lib) mkDefault mkIf mkForce mkMerge mkOverride;
    machine = prefix: services:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit (pkgsLinux.stdenv.hostPlatform) system;
        specialArgs = {inherit (top) inputs;};
        modules = [
          {
            imports = with top.self.modules.nixos; [systemd sops secrets mesh];
            system.stateVersion = "26.11";
            idr.mesh.enable = true;
            idr.mesh.etcd.main = {
              ipv6Prefix = prefix;
              endpoint = "http://localhost:2379";
              username = "test";
              password.path = "/run/test-password";
            };
            idr.network.dns.ipv6Prefix = "fd01:2222:3333";
            system.services = services;
          }
        ];
      }).config;
    file = service: service.configData."nginx.conf".source;
    text = service: (file service).text;
    failed = service: lib.filter (a: !a.assertion) service.assertions;
    invalid = service: !(builtins.tryEval (text service)).success;
    web = settings: {
      imports = [nginx];
      idr.nginx = {inherit settings;};
    };
    source = {
      sopsFile = ../../testing/fixtures/runtime-secrets/initial.enc.json;
      key = "api_token";
    };

    # Exercise the actual option and file, including syntax a third-party
    # module could supply that the stock binary would not understand.
    base = web {
      worker_processes = mkOverride 125 1;
      env = mkDefault "PATH";
      mail = {};
      stream.server.unused.listen = 10000;
      http = {
        gzip = mkDefault true;
        upstream.backend.server = {
          backup = "127.0.0.1:9001 backup";
          primary = "127.0.0.1:9000";
        };
        server = {
          removed.ssl_certificate = source;
          site = {
            listen = "[::]:8080";
            include.private = {
              priority = "invalid until removed";
              value = source;
            };
            location = {
              "/gone".include = source;
              "/api/" = {
                add_header = "X-Test same";
                proxy_set_header = {
                  host = "Host $host";
                  client = "X-Real-IP $remote_addr";
                };
                proxy_pass = "http://backend";
              };
              first = {
                _args = "~ ^/items";
                priority = 30;
                return = 401;
              };
              second._args = "~ ^/items";
            };
          };
        };
      };
    };
    merged = {
      imports = [base];
      idr.nginx.settings = mkMerge [
        {
          worker_processes = mkOverride 120 "auto";
          env.default.priority = 10;
          env.extra = "LANG";
          error_log = null;
          events = mkForce {};
          stream = mkForce null;
          http = {
            priority = 20;
            include = mkForce null;
            gzip = false;
            upstream.backend = {
              priority = 1;
              server = {
                primary = mkForce "127.0.0.1:9100";
                backup = mkForce null;
              };
            };
            server = {
              removed = mkForce null;
              site = {
                value = mkIf false "unused";
                include.private.value = mkForce null;
                location."/gone" = mkForce null;
                location."/api/" = {
                  priority = 20;
                  add_header.default.priority = 100;
                  add_header.again = mkForce (mkMerge [
                    {priority = 300;}
                    (mkIf true {value = "X-Test same";})
                  ]);
                  proxy_set_header.host = mkForce null;
                  proxy_set_header.client = {
                    value = mkForce "X-Forwarded-For $proxy_add_x_forwarded_for";
                    priority = 200;
                  };
                };
                location.first.priority = mkForce 10;
              };
            };
          };
        }
        (mkIf true {
          mail = mkForce {
            extension.entry = {
              _args = "foo bar";
              _value = "x";
              __value = "y";
              __args = "z";
              __type = "custom";
              _priority = 1.5;
              _sopsFile = "";
              ignored = mkIf false source;
              disabled.one.value = mkIf false source;
            };
          };
        })
      ];
    };

    appId = "aaaaaaaaaaaa";
    gatewayId = "bbbbbbbbbbbb";
    prefix = "fd00:aaaa:bbbb";
    app =
      (machine prefix {
        application = {config, ...}: {
          imports = [nginx-gateways];
          idr.mesh.id = appId;
          idr.secrets.file = source;
          idr.nginx.gateways = {
            local.settings = mkOverride 80 {events = {};};
            remote.settings.http.server.site.auth_basic_user_file.default.value = {
              template = "user:$HASH";
              secrets.HASH = source // {recipientMachines = ["external-gateway"];};
            };
            frontend = {
              mesh = {
                id = gatewayId;
                psk.exec = "printf test";
                upstreams.application.port = 9000;
                upstreams.other.port = 9001;
              };
              settings.http.server.site = {
                listen = mkDefault "[::]:8081";
                location."/".auth_basic_user_file = config.idr.secrets.file;
                location."/".proxy_pass = "http://application";
                location."/secret".include = source;
              };
            };
          };
        };
      }).system.services.application;
    inherit (app.idr.nginx) gateways;
    receive = id: {
      imports = [gateways.frontend.module];
      idr.mesh = {inherit id;};
    };
    malformed =
      (machine prefix {
        mixed = web {
          test.one = {
            value = "value";
            child = 1;
          };
        };
        badOrder = web {test.one.priority = "high";};
        list = web {test = ["bad"];};
      }).system.services;
    system = machine prefix {
      inherit merged;
      empty = web {};
      monitored = {
        imports = [nginx];
        idr.nginx.exporter.enable = true;
      };
      exposed = {
        imports = [nginx];
        idr.nginx.exporter.enable = true;
        idr.nginx.settings.http.server.idr-status.listen.extra = 9000;
      };
      addressed = web {http.server.site.listen = "[2001:db8::1]:8081";};
      socket = web {http.server.site.listen = "unix:/run/idr-nginx-socket/http.sock";};
      root = {
        imports = [base];
        idr.nginx.settings = mkForce (mkMerge [{events = {};} (mkIf false {mail = {};})]);
      };
      subtree = {
        imports = [base];
        idr.nginx.settings.http = mkForce {
          server.site = {
            listen = 8080;
            root = ./.;
            include.file = pkgsLinux.nginx;
          };
        };
      };
      replaced = {
        imports = [base];
        idr.nginx.settings.http = {
          upstream = mkForce {_value.server.first = "127.0.0.1:9999";};
          server.removed = mkForce {listen = 8800;};
          server.site = {
            include = mkForce {};
            location."/gone" = mkForce {};
            location."/api/".proxy_pass = mkForce "http://_value";
            location."/api/".proxy_set_header = mkForce {host = "Host $host";};
          };
        };
      };
      implicit = {
        imports = [(web {http.server.site.listen = "[::]:8080";})];
        idr.nginx.settings.http.server.site.listen = mkForce null;
      };
      local.imports = [gateways.local.module];
      wrong = receive "cccccccccccc";
      gateway = {
        imports = [(receive gatewayId)];
        idr.nginx.settings.http = {
          server.site = {
            listen = "[::]:8080";
            location."/secret" = mkForce null;
          };
          upstream.application = {
            zone = "custom 64k";
            server.${appId}.priority = 10;
          };
          upstream.other = mkForce null;
        };
      };
    };
    inherit (system.system) services;
    inherit (services) gateway;
    other = (machine "fd00:aaaa:cccc" {proxy = receive gatewayId;}).system.services.proxy;
    backend = app.idr.mesh.peers.${gatewayId};
    peer = gateway.idr.mesh.peers.${appId};
    resolver = system.idr.network.dns.profiles.gateway.serverAddress;
    secret = lib.head gateway.idr.secrets-used;
  in {
    checks.nginx-evaluation = assert lib.assertMsg ((text services.merged)
      == ''
        env PATH;
        http {
          upstream backend {
            server 127.0.0.1:9100;
          }
          access_log off;
          gzip off;
          server {
            location ~ ^/items {
              return 401;
            }
            location /api/ {
              add_header X-Test same;
              proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
              add_header X-Test same;
              proxy_pass http://backend;
            }
            listen [::]:8080;
            location ~ ^/items {
            }
          }
        }
        env LANG;
        events {
        }
        mail {
          extension foo bar {
            _args z;
            _type custom;
            _value y;
            priority 1.5;
            sopsFile;
            value x;
          }
        }
        worker_processes auto;
      '') "Unexpected merged Nginx configuration\n${text services.merged}";
    assert failed services.merged == [] && services.merged.idr.secrets-used == [];
    assert text services.root == "events {\n}\n" && text services.local == text services.root;
    assert !services.local.idr.mesh.enable && services.local.idr.mesh.peers == {};
    assert lib.hasInfix (builtins.unsafeDiscardStringContext "root ${./.};") (text services.subtree);
    assert lib.hasInfix (builtins.unsafeDiscardStringContext "include ${pkgsLinux.nginx};") (text services.subtree);
    assert services.subtree.idr.secrets-used == [] && !(lib.hasInfix "gzip" (text services.subtree));
    assert services.replaced.idr.secrets-used == [] && failed services.replaced == [];
    assert lib.all (s: lib.hasInfix s (text services.replaced)) ["upstream _value {" "listen 8800;" "location /gone {" "proxy_set_header Host $host;"];
    assert !lib.any (s: lib.hasInfix s (text services.replaced)) ["upstream backend {" "X-Real-IP" "ssl_certificate"];
    assert lib.all invalid (lib.attrValues malformed);
    assert lib.any (a: lib.hasInfix "listen" a.message && lib.hasInfix "site" a.message) (failed services.implicit);
    assert !services.empty.idr.mesh.enable && services.empty.idr.network.resolver == null && !(lib.hasInfix "listen " (text services.empty));
    assert !(system.systemd.services ? empty-exporter) && services.empty.idr.telemetry.metrics == {};
    assert failed services.monitored == [] && lib.hasInfix "listen unix:/run/idr-nginx-monitored/status/nginx.sock;" (text services.monitored);
    assert services.monitored.idr.telemetry.metrics.nginx.tcp.unit == "exporter" && services.monitored.idr.telemetry.metrics.nginx.tcp.port == 9113;
    assert lib.any (a: lib.hasInfix "idr-status" a.message) (failed services.exposed);
    assert lib.all (svc: failed svc != [] && svc.idr.mesh.peers == {} && text svc == text services.empty) [services.wrong other];
    assert failed gateway == [] && failed app == [];
    assert app.idr.secrets-recipients
    == [
      {
        file = source.sopsFile;
        recipientMachines = ["external-gateway"];
      }
    ];
    assert backend.psk.source.exec == peer.psk.source.exec && backend.psk.path != peer.psk.path;
    assert map (grant: grant.port) backend.activeInbound == [9000 9001] && peer.activeInbound == [];
    assert lib.hasInfix "listen [::]:8080;" (text gateway) && !(lib.hasInfix "upstream other" (text gateway));
    assert gateway.idr.network.resolver == resolver;
    assert lib.hasInfix "upstream application {\n    server ${appId}.mesh:9000 resolve;\n    resolver [${resolver}] ipv4=off valid=2s;\n    zone custom 64k;" (text gateway);
    assert lib.length gateway.idr.secrets-used == 1 && secret.path != app.idr.secrets.file.path && secret.source.key == source.key;
    assert lib.hasInfix "auth_basic_user_file ${secret.path};" (text gateway);
    assert gateway.idr.secrets-reloads == [secret.reloadTarget] && system.systemd.services.gateway.serviceConfig.SupplementaryGroups == [secret.group];
      pkgsLinux.linkFarm "nginx-evaluation" {
        empty = file services.empty;
        monitored = file services.monitored;
        addressed = file services.addressed;
        socket = file services.socket;
        gateway = file gateway;
      };
  };
}
