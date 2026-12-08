top: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) types mkOption;
  cfg = config.idr.etcd;
  secret = top.idr-lib.types.secret;
  memberAddress = clusterName: name: top.idr-lib.mkIPv6 cfg.privateNetwork.ipv6Prefix (builtins.toJSON [clusterName name]);
  package = mkOption {
    type = types.package;
    default = pkgs.etcd;
    defaultText = lib.literalExpression "pkgs.etcd";
    description = "etcd package to use.";
  };
  endpoints = mkOption {
    type = types.listOf (types.submodule {
      options = {
        domain = mkOption {
          type = types.str;
          description = "Client endpoint hostname, matching its TLS certificate.";
        };
        port = mkOption {
          type = types.port;
          default = 2379;
          description = "Client endpoint HTTPS port.";
        };
        ip = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Optional address to add to /etc/hosts for this endpoint.";
        };
      };
    });
    description = "Cluster client endpoints.";
  };
  caCert = mkOption {
    type = types.nullOr types.path;
    default = null;
    description = "Public CA certificate for cluster endpoints; null uses system trust. When it changes, the certificates before it stay trusted until every endpoint is accepted with the new one.";
  };
  rbac = mkOption {
    default = null;
    description = "Authoritative users and roles; configure on one host per cluster.";
    type = types.nullOr (types.submodule {
      options = {
        inherit package endpoints caCert;
        rootPassword = mkOption {
          type = secret;
          description = "Root password, also used to bootstrap authentication in a new cluster.";
        };
        roles = mkOption {
          default = {};
          type = types.attrsOf (types.submodule {
            options.permissions = mkOption {
              default = [];
              type = types.listOf (types.submodule {
                options = {
                  target = mkOption {
                    type = types.oneOf [
                      types.str
                      (types.submodule {
                        options = {
                          from = mkOption {
                            type = types.str;
                            description = "First key of the range.";
                          };
                          to = mkOption {
                            type = types.nullOr types.str;
                            default = null;
                            description = "The key that the range ends before; `null` for every key from `from` on.";
                          };
                        };
                      })
                    ];
                    description = "Exact key, prefix, or a range with inclusive from and exclusive to, which has no end without to.";
                  };
                  access = mkOption {
                    type = types.enum ["read" "write" "readwrite"];
                    default = "read";
                    description = "Allowed operations on this key or range.";
                  };
                  prefix = mkOption {
                    type = types.bool;
                    default = false;
                    description = "Interpret a string target as a key prefix.";
                  };
                };
              });
              description = "Permissions granted to this role.";
            };
          });
          description = "Managed roles; the built-in root role is retained.";
        };
        users = mkOption {
          default = {};
          type = types.attrsOf (types.submodule {
            options = {
              password = mkOption {
                type = secret;
                description = "etcd user password, such as a SOPS key in another machine's password file.";
              };
              roles = mkOption {
                type = types.listOf types.str;
                default = [];
                description = "Roles granted to this user.";
              };
            };
          });
          description = "Managed users; the administrator root account is retained.";
        };
      };
    });
  };
in {
  options.idr.etcd = {
    enable = mkOption {
      type = types.bool;
      default =
        lib.any (cluster:
          lib.any (instance: instance.enable) (lib.attrValues cluster.instances)
          || cluster.rbac != null) (lib.attrValues cfg.clusters)
        || lib.any (proxy: proxy.enable) (lib.attrValues cfg.proxy);
      defaultText = "Enabled when instances, proxies, or RBAC are configured.";
      description = "Whether to enable the configured etcd services.";
    };
    metrics.textfileDirectory = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/var/lib/node-exporter-textfile";
      description = ''
        Directory of the node exporter's textfile collector, which only root may
        change. Members that issue
        their certificates write when theirs expires there, as
        `idr-etcd-tls-<cluster>@<member>.prom`, and proxies how much of
        replaced certificate authorities they still trust or need, as
        `idr-etcd-trust-<proxy>.prom`.
      '';
    };
    privateNetwork = {
      ipv6Prefix = mkOption {
        type = types.strMatching "[0-9a-fA-F]{4}(:[0-9a-fA-F]{4}){2}";
        default = "fdc1:ae6a:1782";
        description = "IPv6 /48 prefix as three full hexadecimal groups.";
      };
      listenPort = mkOption {
        type = types.port;
        description = "Local WireGuard UDP port for communication between members.";
      };
      privKey = mkOption {
        type = secret;
        description = "This host's WireGuard private key.";
      };
      peers = mkOption {
        default = [];
        type = types.listOf (types.submodule {
          options = {
            endpoint = {
              address = mkOption {
                type = types.str;
                description = "Remote host's public IPv4 or IPv6 address.";
              };
              port = mkOption {
                type = types.port;
                description = "Remote host's WireGuard UDP port.";
              };
            };
            pubKey = mkOption {
              type = types.str;
              description = "Remote host's WireGuard public key.";
            };
            psk = mkOption {
              type = secret;
              description = "WireGuard preshared key for this pair of hosts.";
            };
            etcdPeers = mkOption {
              type = types.attrsOf (types.listOf types.str);
              description = "etcd member names hosted by this WireGuard peer, keyed by cluster name.";
            };
          };
        });
        description = "WireGuard peers hosting other etcd members.";
      };
    };
    clusters = mkOption {
      default = {};
      description = "etcd clusters, keyed by cluster name.";
      type = types.attrsOf (types.submodule ({name, ...}: let
        clusterName = name;
      in {
        options = {
          instances = mkOption {
            default = {};
            description = "Local etcd members, keyed by cluster-wide member name.";
            type = types.attrsOf (types.submodule ({name, ...}: {
              options = {
                inherit package;
                enable = mkOption {
                  type = types.bool;
                  default = true;
                  description = "Whether to run this member.";
                };
                dataDir = mkOption {
                  type = types.path;
                  description = "Existing persistent directory or mounted dataset for member data.";
                };
                autoCompactionRetention = mkOption {
                  type = types.str;
                  default = "24h";
                  description = "Revision history retention; 0 disables automatic compaction.";
                };
                quotaBackendBytes = mkOption {
                  type = types.ints.positive;
                  default = 8 * 1024 * 1024 * 1024;
                  defaultText = "8 GiB";
                  description = "Size of the member's database, in bytes, at which etcd stops accepting writes. etcd recommends at most 8 GiB.";
                };
                settings = mkOption {
                  type = types.attrsOf (types.oneOf [types.bool types.int types.str secret]);
                  default = {};
                  example = lib.literalExpression ''
                    {
                      heartbeat-interval = 250;
                      election-timeout = 2500;
                    }
                  '';
                  description = ''
                    etcd's own options by their command-line names, without the
                    leading `--`. A setting replaces the module's default for
                    the same option. An option that takes a file also takes a
                    secret, whose path etcd gets; a change of it restarts the
                    member. `trusted-ca-file` and `client-cert-auth` make etcd
                    require a client certificate, which the RBAC controller and
                    the local proxies do not present. Evaluation checks matching
                    endpoints on this machine only. Check clients on other
                    machines before enabling either option.
                  '';
                };
                ca = mkOption {
                  type = types.nullOr types.raw;
                  default = null;
                  example = lib.literalExpression ''top.config.idr.certs."etcd-<id>"'';
                  description = ''
                    The cluster's certificate authority from `idr.certs`,
                    declared with `ca = true`. The member issues its own
                    certificate with it, for `publicHostname`, and issues it
                    again each day. Set this or `cert` and `certKey`.
                  '';
                };
                certDays = mkOption {
                  type = top.idr-lib.types.atLeast 3;
                  default = 7;
                  description = "Days for which a certificate that the member issues with `ca` is valid.";
                };
                crossCertificates = mkOption {
                  type = types.ints.positive;
                  default = 4;
                  description = ''
                    How many replacements of `ca` back the member still serves
                    clients that trust only an earlier authority.
                  '';
                };
                cert = mkOption {
                  type = types.nullOr secret;
                  default = null;
                  description = "Client endpoint TLS certificate chain in PEM format, without `ca`.";
                };
                certKey = mkOption {
                  type = types.nullOr secret;
                  default = null;
                  description = "Client endpoint TLS private key in PEM format, without `ca`.";
                };
                clusterToken = mkOption {
                  type = types.str;
                  description = "Bootstrap token shared by all members of this cluster.";
                };
                initialClusterState = mkOption {
                  type = types.enum ["new" "existing"];
                  default = "new";
                  description = "Whether an uninitialized member bootstraps a new cluster or joins an existing one.";
                };
                publicHostname = mkOption {
                  type = types.str;
                  description = "Advertised client hostname, matching the TLS certificate.";
                };
                publicPort = mkOption {
                  type = types.port;
                  default = 2379;
                  description = "HTTPS client listening port; local instances need distinct ports.";
                };
                allowedIPs = mkOption {
                  type = types.listOf types.str;
                  default = [];
                  description = "IPv4 or IPv6 client addresses or CIDR ranges allowed through the firewall.";
                };
                address = mkOption {
                  internal = true;
                  readOnly = true;
                  type = types.str;
                  default = memberAddress clusterName name;
                  defaultText = "IPv6 address derived from the cluster and member names.";
                };
                peers = mkOption {
                  default = {};
                  type = types.attrsOf (types.submodule ({name, ...}: {
                    options.address = mkOption {
                      internal = true;
                      readOnly = true;
                      type = types.str;
                      default = memberAddress clusterName name;
                      defaultText = "IPv6 address derived from the cluster and peer names.";
                    };
                  }));
                  description = "Other members in the initial cluster, keyed by member name.";
                };
              };
            }));
          };
          inherit rbac;
        };
      }));
    };
    proxy = mkOption {
      default = {};
      description = "Local gRPC proxies, exposed at <name>.etcd.internal:1023.";
      type = types.attrsOf (types.submodule {
        options = {
          inherit endpoints caCert;
          package =
            package
            // {
              default = pkgs.etcd.overrideAttrs (old: {
                patches =
                  (old.patches or [])
                  ++ [
                    ./grpc-proxy-disable-kv-cache.patch
                    ./grpc-proxy-forward-lease-keepalive.patch
                    ./grpc-proxy-reconnect-backoff.patch
                    ./grpc-proxy-watch-auth.patch
                  ];
              });
              defaultText = "pkgs.etcd with gRPC proxy patches";
            };
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Whether to run this proxy.";
          };
          extraArgs = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "Additional arguments to etcd grpc-proxy start.";
          };
        };
      });
    };
  };
}
