top: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) types mkOption;
  member = import ./member.nix {inherit top lib pkgs;};
  host = import ./host.nix {inherit top lib pkgs;};
  cfg = config.idr.etcd;
  secret = top.idr-lib.types.secret;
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
              options =
                member.options
                // host.options cfg.privateNetwork.ipv6Prefix clusterName name
                // {
                  enable = mkOption {
                    type = types.bool;
                    default = true;
                    description = "Whether to run this member.";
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
                    ./grpc-proxy-watch-ended.patch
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
