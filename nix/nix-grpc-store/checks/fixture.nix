# What the nix-grpc-store checks share, on the mesh's fixture: a test PKI,
# an OpenID provider, Nix signing keys, derivations to build and helpers for
# the test scripts. Every key here is a public test fixture that protects
# only synthetic data.
{top}: {
  config,
  lib,
  meshFixture,
  ...
}: let
  pkgs = config.nodes.alpha.nixpkgs.pkgs;
  inherit (pkgs.stdenv.hostPlatform) system;
  # The test driver numbers machines in their names' order; checks with
  # gamma also have delta.
  hosts = {
    alpha = "192.168.1.1";
    beta = "192.168.1.2";
    delta = "192.168.1.3";
    gamma = "192.168.1.4";
  };
  issuer = "https://idp.test:8443";

  # Certificates: servers', clients' with common names, a rogue authority's,
  # tunnelled builders' by SPIFFE ID and by name, and clients' by SPIFFE ID.
  pki = pkgs.runCommand "nix-grpc-store-test-pki" {nativeBuildInputs = [pkgs.openssl];} ''
    mkdir $out
    cd $out
    authority() {
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 -subj "/CN=$2" \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
        -keyout $1.key -out $1.pem 2>/dev/null
    }
    leaf() {
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "$3" -keyout $1.key -out $1.csr 2>/dev/null
      printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth,clientAuth\n%s\n' "$4" > $1.ext
      openssl x509 -req -in $1.csr -CA $2.pem -CAkey $2.key -set_serial 0x$(openssl rand -hex 8) \
        ''${5:--days 3650} -extfile $1.ext -out $1.pem 2>/dev/null
      rm $1.csr $1.ext
    }
    authority server-ca "nix-grpc-store test servers"
    authority client-ca "nix-grpc-store test clients"
    authority rogue-ca "rogue"
    authority tunnel-ca "tunnel.test"
    leaf store server-ca /CN=store.test "subjectAltName=DNS:store.test,IP:${hosts.alpha}"
    leaf store-renewed server-ca /CN=store.test "subjectAltName=DNS:store.test,IP:${hosts.alpha}"
    leaf farm server-ca /CN=farm.test "subjectAltName=DNS:farm.test,IP:${hosts.alpha},IP:${hosts.delta}"
    leaf idp server-ca /CN=idp.test "subjectAltName=DNS:idp.test,IP:${hosts.alpha},IP:${hosts.beta}"
    leaf ci client-ca /CN=ci-runner ""
    leaf dev client-ca /CN=dev-alice ""
    leaf mirror client-ca /CN=mirror-1 ""
    leaf special client-ca /CN=mirror-special ""
    leaf stranger client-ca /CN=stranger ""
    leaf rogue rogue-ca /CN=ci-runner ""
    leaf expired client-ca /CN=ci-old "" "-not_before 20200101000000Z -not_after 20200102000000Z"
    leaf tunnel-builder tunnel-ca "/O=tunnel" "subjectAltName=URI:spiffe://tunnel.test/farm/worker/remote-1"
    leaf tunnel-named tunnel-ca "/O=tunnel/CN=worker-2" ""
    leaf tunnel-stranger tunnel-ca "/O=tunnel/CN=stranger-1" ""
    leaf tunnel-gateway tunnel-ca "/O=tunnel" "subjectAltName=URI:spiffe://tunnel.test/gateway"
    # A client of the client authority with a builder's name.
    leaf impostor client-ca /CN=worker-impostor ""
    # Clients known by their SPIFFE IDs, of a trust domain of their own.
    authority spiffe-client-ca "clients.test"
    leaf spiffe-client spiffe-client-ca "/O=clients" "subjectAltName=URI:spiffe://clients.test/ci"
    bundle() { printf '"%s":{"keys":[{"kty":"EC","use":"x509-svid","x5c":["%s"]}]}' "$1" "$(openssl x509 -in $2.pem -outform der | base64 -w0)"; }
    printf '{"trust_domains":{%s}}' "$(bundle tunnel.test tunnel-ca)" > tunnel-bundle.json
    printf '{"trust_domains":{%s,%s}}' "$(bundle clients.test spiffe-client-ca)" "$(bundle tunnel.test tunnel-ca)" > client-bundle.json
  '';
  # A runtime secret of one of its files.
  file = name: {
    exec = "cat ${pki}/${name}";
    secrets = {};
  };

  # Nix signing keys, as nix-grpc-store's own tests have them.
  signing = {
    secret = "nix-grpc-test-1:1/icU6Hlts+rG2LxnM8NoIMcrLWAzdCgJEOLjewE8DxGQKUPC9+LF07Ci6sEjhQP2G50TfF9TkQFBwwVRW5FXw==";
    public = "nix-grpc-test-1:RkClDwvfixdOwourBI4UD9hudE3xfU5EBQcMFUVuRV8=";
  };
  cacheSigning = {
    secret = "farm-test-1:1/icU6Hlts+rG2LxnM8NoIMcrLWAzdCgJEOLjewE8DxGQKUPC9+LF07Ci6sEjhQP2G50TfF9TkQFBwwVRW5FXw==";
    public = "farm-test-1:RkClDwvfixdOwourBI4UD9hudE3xfU5EBQcMFUVuRV8=";
  };

  issuerRoutes = {
    issuer = {
      proto = "tcp";
      port = 8443;
      destinations = [hosts.beta];
    };
  };

  # A niks3 cache on alpha, on PostgreSQL and Garage, whose API is at port
  # 5751 and whose reads need a password, at port 5752.
  cache = rec {
    apiToken = "farm-token-that-is-at-least-36-characters-long";
    niks3Url = "http://niks3.test:5751";
    cacheUrl = "http://cache.test:5752";
    # A space in the password, which a netrc file takes quoted.
    reader = {
      user = "farm";
      password = "public test-reader";
    };
    netrc = "machine cache.test login ${reader.user} password \"${reader.password}\"";
    s3Key = "GK0123456789abcdef01234567";
    s3Secret = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    # What a client of the cache reaches, as `idr.network.links.physical.routes`
    # rules: the API, the reads, and Garage on 9000, where uploads go. Not
    # through a forward proxy, as the guide's are: it refuses these private
    # addresses.
    access = {
      cache = {
        proto = "tcp";
        port = {
          from = 5751;
          to = 5752;
        };
        destinations = [hosts.alpha];
      };
      garage = {
        proto = "tcp";
        port = 9000;
        destinations = [hosts.alpha];
      };
    };
    module = {
      services.postgresql = {
        enable = true;
        ensureDatabases = ["niks3"];
        ensureUsers = [
          {
            name = "niks3";
            ensureDBOwnership = true;
          }
        ];
      };
      users.users.niks3 = {
        isSystemUser = true;
        group = "niks3";
      };
      users.groups.niks3 = {};
      services.garage = {
        enable = true;
        package = pkgs.garage_2;
        settings = {
          replication_factor = 1;
          rpc_bind_addr = "127.0.0.1:3901";
          rpc_secret = "5c1915fa04d0b6739675c61bf5907eb0fe3d9c69850c83820f51b4d25d13868c";
          s3_api = {
            s3_region = "us-east-1";
            api_bind_addr = "0.0.0.0:9000";
          };
        };
      };
      systemd.services.garage-setup = {
        requires = ["garage.service"];
        after = ["garage.service"];
        wantedBy = ["multi-user.target"];
        path = [pkgs.garage_2];
        script = ''
          for i in $(seq 60); do garage status && break; sleep 1; done
          garage layout assign -z test -c 1G "$(garage node id -q | cut -d@ -f1)" || true
          garage layout apply --version 1 || true
          garage key import --yes -n farm ${s3Key} ${s3Secret} || true
          garage bucket create farm || true
          garage bucket allow --read --write --owner farm --key farm
        '';
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
      };
      systemd.services.niks3 = {
        wantedBy = ["multi-user.target"];
        requires = ["postgresql.target" "garage-setup.service"];
        after = ["garage-setup.service" "postgresql.target"];
        serviceConfig = {
          User = "niks3";
          ExecStart = lib.escapeShellArgs [
            "${pkgs.callPackage ../niks3.nix {}}/bin/niks3-server"
            "--http-addr"
            "0.0.0.0:5751"
            "--db"
            "host=/run/postgresql user=niks3 dbname=niks3 sslmode=disable"
            "--s3-endpoint"
            "s3.test:9000"
            "--s3-bucket"
            "farm"
            "--s3-use-ssl=false"
            "--s3-access-key-path"
            (pkgs.writeText "s3-key" s3Key)
            "--s3-secret-key-path"
            (pkgs.writeText "s3-secret" s3Secret)
            "--api-token-path"
            (pkgs.writeText "niks3-token" apiToken)
            "--sign-key-path"
            (pkgs.writeText "signing-key" cacheSigning.secret)
            "--enable-read-proxy"
            "--cache-url"
            cacheUrl
          ];
          Restart = "on-failure";
        };
      };
      services.nginx = {
        enable = true;
        virtualHosts.cache = {
          listen = [
            {
              addr = "0.0.0.0";
              port = 5752;
            }
          ];
          locations."/" = {
            proxyPass = "http://127.0.0.1:5751";
            basicAuthFile = pkgs.runCommand "htpasswd" {nativeBuildInputs = [pkgs.apacheHttpd];} "htpasswd -nbB ${lib.escapeShellArgs [reader.user reader.password]} > $out";
          };
        };
      };
      networking.firewall.allowedTCPPorts = [5751 5752 9000];
    };
  };

  python = pkgs.python3.withPackages (ps: [ps.pyjwt ps.cryptography]);
  idp = idpAt issuer;
  idpAt = issuerUrl: {
    systemd.services.test-idp = {
      wantedBy = ["multi-user.target"];
      after = ["network.target"];
      serviceConfig = {
        ExecStart = "${python}/bin/python3 ${./idp.py} ${issuerUrl} 8443 ${pki}/idp.pem ${pki}/idp.key";
        Restart = "always";
      };
    };
    networking.firewall.allowedTCPPorts = [8443];
  };

  derivations = ./derivations.nix;

  # A mesh machine beyond the fixture's alpha and beta.
  meshMachine = name: {
    idr.mesh = {
      publicAddresses = [hosts.${name}];
      etcd.main = {
        username = "mesh-${name}";
        password.exec = "printf %s public-test-mesh-${name}";
      };
    };
  };

  # A mesh service that only waits, as a CI runner on the mesh: the test
  # runs its client in the service's namespaces. `peer` is the module that
  # the service it uses has for it.
  meshClient = id: peer: {
    imports = [top.self.modules.service.mesh peer];
    idr.mesh.id = id;
    process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
    systemd.service = {
      wantedBy = lib.mkOverride 900 [];
      serviceConfig.DynamicUser = true;
    };
  };

  # An ingress role: an Envoy service with an HTTPS listener on 443 that
  # presents the site's certificate, and whose routes the services behind
  # it give, by the modules of their gateway entries.
  ingress = id: modules: service: let
    typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
  in {
    imports = [top.self.modules.service.envoy] ++ modules;
    idr.network.links.physical.publish.grpc = {
      proto = "tcp";
      sources = top.idr-lib.allNetworks;
      port = 443;
    };
    idr.mesh = {
      inherit id;
    };
    idr.secrets = {
      site-cert = file "farm.pem";
      site-key = file "farm.key";
    };
    idr.envoy.httpRedirect.enable = false;
    idr.envoy.resources = {
      secrets = [
        {
          name = "site";
          tls_certificate = {
            certificate_chain = service.config.idr.secrets.site-cert;
            private_key = service.config.idr.secrets.site-key;
          };
        }
      ];
      listeners = [
        {
          name = "https";
          address.socket_address = {
            address = "::";
            port_value = 443;
            ipv4_compat = true;
          };
          # As the Envoy guide's: the server name picks the chain, which
          # lets a service have one of its own.
          listener_filters = [
            {
              name = "envoy.filters.listener.tls_inspector";
              typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
            }
          ];
          filter_chain_matcher.on_no_match.action = {
            # A client that calls by address sends no server name.
            name = "site";
            typed_config = {
              "@type" = "type.googleapis.com/google.protobuf.StringValue";
              value = "site";
            };
          };
          filter_chain_matcher.matcher_tree = {
            input = {
              name = "server-name";
              typed_config = typed "matching.common_inputs.network.v3.ServerNameInput";
            };
            custom_match = {
              name = "domains";
              typed_config = {
                "@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                domain_matchers = [
                  {
                    domains = ["*"];
                    on_match.action = {
                      name = "site";
                      typed_config = {
                        "@type" = "type.googleapis.com/google.protobuf.StringValue";
                        value = "site";
                      };
                    };
                  }
                ];
              };
            };
          };
          filter_chains = [
            {
              name = "site";
              transport_socket = {
                name = "envoy.transport_sockets.tls";
                typed_config =
                  typed "transport_sockets.tls.v3.DownstreamTlsContext"
                  // {
                    common_tls_context = {
                      alpn_protocols = ["h2" "http/1.1"];
                      tls_certificate_sds_secret_configs = [{name = "site";}];
                    };
                  };
              };
              filters = [
                {
                  name = "envoy.filters.network.http_connection_manager";
                  typed_config =
                    typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
                    // {
                      stat_prefix = "https";
                      rds.route_config_name = "https";
                      http_filters = [
                        {
                          name = "envoy.filters.http.router";
                          typed_config = typed "filters.http.router.v3.Router";
                        }
                      ];
                    };
                }
              ];
            }
          ];
        }
      ];
      routes = [{name = "https";}];
    };
    systemd.service.wantedBy = lib.mkOverride 900 [];
  };

  script =
    meshFixture.script
    + ''
      import json, shlex

      # A Nix command in the namespaces of the mesh service `ci`, where its
      # peers' names resolve.
      def as_ci(*args):
          return inside("env HOME=/tmp " + nix(*args), "ci")

      PKI = "${pki}"
      ISSUER = "${issuer}"
      DERIVATIONS = "/etc/nix-grpc-store-test/derivations.nix"

      # A grpc:// store URI with the client's certificate and key, a token
      # file, or neither.
      def grpc(address, cert=None, token=None, extra=None):
          params = {}
          if cert:
              params["client-cert"] = f"/run/test-pki/{cert}.pem"
              params["client-key"] = f"/run/test-pki/{cert}.key"
          if token:
              params["token-file"] = token
          params.update(extra or {})
          query = "&".join(f"{k}={v}" for k, v in params.items())
          return f"grpc://{address}" + (f"?{query}" if query else "")

      # A token from the provider with exactly these claims, in a file.
      def mint(machine, path, issuer=ISSUER, **claims):
          claims.setdefault("sub", "test-subject")
          body = shlex.quote(json.dumps(claims))
          machine.succeed(
              f"curl --silent --fail --cacert {PKI}/server-ca.pem -H 'content-type: application/json' "
              f"--data {body} {issuer}/mint | jq -r .token > {path}.new && mv {path}.new {path}"
          )
          return path

      def nix(*args):
          return "nix --extra-experimental-features nix-command " + " ".join(args)

      # Builds a test derivation into a store: `args` are nix build's
      # --argstr and --arg for derivations.nix.
      def build(machine, store, args="", eval_store="auto", extra=""):
          return machine.succeed(
              nix("build", "--store", shlex.quote(store), "--eval-store", eval_store, "--impure", "-f", DERIVATIONS,
                  args, extra, "--no-link", "--print-out-paths")
          ).strip()

      # A command that fails, with each of the words in what it prints.
      def refused(machine, command, *words):
          status, output = machine.execute(command + " 2>&1")
          assert status != 0, f"{command} succeeded: {output}"
          for word in words:
              assert word in output, f"{command}: {word!r} is not in: {output}"
          return output

      # Starts a command on its own, as a transient service: one in the
      # background of the test's shell would hold the shell's output open.
      def spawn(machine, name, command):
          status = shlex.quote(f"/root/{name}.status")
          machine.succeed(
              f"rm -f /root/{name}.status /root/{name}.out; systemd-run --unit=spawn-{name} --collect --setenv=HOME=/root --setenv=PATH=/run/wrappers/bin:/run/current-system/sw/bin "
              f"--property=StandardOutput=file:/root/{name}.out --property=StandardError=file:/root/{name}.out "
              f"sh -c {shlex.quote(command + '; echo $? > ' + status)}"
          )

      # The exit status and output of a spawned command, once it has ended.
      def spawned(machine, name, timeout=120):
          machine.wait_until_succeeds(f"test -s /root/{name}.status", timeout=timeout)
          return int(machine.succeed(f"cat /root/{name}.status").strip()), machine.succeed(f"cat /root/{name}.out")

      # A command that succeeds, with what it prints on both streams.
      def accepted(machine, command):
          status, output = machine.execute(command + " 2>&1")
          assert status == 0, f"{command} failed: {output}"
          return output
    '';
  # Hosts outside the mesh, by their addresses, which the name server
  # answers.
  outside = {
    ${hosts.alpha} = ["niks3.test" "cache.test" "s3.test"];
    ${hosts.beta} = ["idp.test"];
  };
in {
  imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
  _module.args.grpcFixture = {inherit pki file signing cacheSigning idp idpAt hosts issuer issuerRoutes meshMachine meshClient ingress script cache;};

  # On beta, apart from the egresses on alpha and delta: a workload reaches
  # no address of its own machine.
  nodes.beta = {
    services.dnsmasq = {
      enable = true;
      resolveLocalQueries = false;
      settings = {
        listen-address = hosts.beta;
        bind-dynamic = true;
        no-resolv = true;
        host-record = lib.concatLists (lib.mapAttrsToList (address: names: map (name: "${name},${address}") names) outside);
      };
    };
    networking.firewall.allowedUDPPorts = [53];
  };

  defaults = {
    imports = [top.self.modules.nixos.nix-grpc-store];
    virtualisation = {
      # Above the mesh fixture's, below a check's own.
      memorySize = lib.mkOverride 60 1536;
    };
    nix.settings = {
      experimental-features = ["nix-command"];
      substituters = lib.mkForce [];
      trusted-public-keys = [signing.public];
    };
    security.pki.certificateFiles = ["${pki}/server-ca.pem"];
    networking.firewall.filterForward = true;
    # The deployment's name server names the hosts outside the
    # mesh, which stay out of /etc/hosts: a workload reads that first, and
    # reaches them through its egress by the names that the mesh gives it.
    # Root's clients call the stores by the names of /etc/hosts.
    networking.nameservers = [hosts.beta];
    idr.network.dns.nameservers = [hosts.beta];
    networking.hosts.${hosts.alpha} = ["store.test" "farm.test"];
    # With the machines' coreutils, which every builder has.
    environment.etc."nix-grpc-store-test/derivations.nix".text = ''
      {...} @ arguments: import ${derivations} (arguments // {coreutils = builtins.storePath "${pkgs.coreutils}";})
    '';
    environment.systemPackages = [pkgs.openssl pkgs.curl pkgs.jq];
    # The clients' certificates and keys, for root.
    systemd.tmpfiles.rules = ["C /run/test-pki 0700 root root - ${pki}"];
    # The derivations' builder.
    system.extraDependencies = [pkgs.busybox pkgs.coreutils];
  };
}
