top: {
  lib,
  pkgs,
  ...
}: let
  inherit (lib) types mkOption;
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
  caBundle = mkOption {
    type = types.nullOr types.path;
    default = null;
    example = lib.literalExpression ''top.config.idr.secrets."etcd-<id>".certificate.caBundle'';
    description = "Complete public trust bundle for HTTPS endpoints, including any retained and prepared CAs. Replaced as a whole on deployment. Leave caCert unset.";
  };
  caCert = mkOption {
    type = types.nullOr types.path;
    default = null;
    description = "A single public CA certificate for HTTPS endpoints. When it changes, earlier certificates stay trusted until every endpoint is accepted with the new one. Leave both caCert and caBundle unset for system trust.";
  };
  rbac = mkOption {
    default = null;
    description = "Authoritative users and roles; configure on one host per cluster.";
    type = types.nullOr (types.submodule {
      options = {
        inherit package caCert caBundle;
        endpoints =
          endpoints
          // {
            default = [];
            description = "Client endpoints of the cluster. When empty, the controller joins the network namespace of the cluster's host member on this machine and uses its private HTTP port.";
          };
        rootPassword = mkOption {
          type = secret;
          description = "Root password, also used to bootstrap authentication in a new cluster.";
        };
        mesh = {
          authority = mkOption {
            type = types.nullOr top.idr-lib.types.meshAuthority;
            default = null;
            description = "Public authority trusted by this controller for enrolled mesh users. Set it with `idr-lib.meshAuthority` independently of the clients.";
          };
          allowRollback = mkOption {
            type = types.bool;
            default = true;
            description = "Accept earlier signed declarations above the stored floor. When disabled, acceptance raises the per-machine floor to the accepted generation.";
          };
          minimumGeneration = mkOption {
            type = types.attrsOf types.ints.unsigned;
            default = {};
            description = "Minimum signed generation to accept, by enrolled etcd username. Raising a floor persists in this etcd cluster even if the option is later lowered.";
          };
        };
        roles = mkOption {
          default = {};
          type = types.attrsOf (types.submodule {
            options.meshRegistration = mkOption {
              type = types.nullOr types.raw;
              default = null;
              internal = true;
              description = "Authority for lease proofs of one mesh account.";
            };
            options.meshAccess = mkOption {
              type = types.nullOr types.raw;
              default = null;
              internal = true;
              description = "Identity enrolled by idr-lib.meshRbac for dynamic service permissions.";
            };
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
              overlap = mkOption {
                default = null;
                type = types.nullOr (types.submodule {
                  options = {
                    name = mkOption {
                      type = types.nonEmptyStr;
                      description = "Second login with the same roles and the previous password.";
                    };
                    retainFor = mkOption {
                      type = types.ints.unsigned;
                      default = 86400;
                      description = "Seconds to accept the previous password after promotion.";
                    };
                  };
                });
                description = "Add a second login during password rotation for clients that know both names.";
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
        description = "Local WireGuard UDP port for communication between members. Needed once a member has peers.";
      };
      privKey = mkOption {
        type = secret;
        description = "This host's WireGuard private key. Needed once a member has peers.";
      };
      endpoint = mkOption {
        type = types.raw;
        readOnly = true;
        description = "Where the hosts of the other members find this one through `idr.connectivity`. Give it as this host's `endpoint` in their `peers`, with the `address` of a host that has a fixed one.";
      };
      peers = mkOption {
        default = [];
        type = types.listOf (types.submodule {
          options = {
            endpoint = {
              address = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Remote host's fixed public IPv4 or IPv6 address, if it has one.";
              };
              port = mkOption {
                type = types.port;
                description = "Remote host's WireGuard UDP port.";
              };
              connectivityPort = mkOption {
                type = types.port;
                default = 61009;
                description = "Remote host's `idr.connectivity.listenPort`.";
              };
              lan = mkOption {
                type = types.nullOr types.raw;
                default = null;
                description = "Remote host's `idr.connectivity.lan.endpoint`, to find it on the local network.";
              };
              workspaceAddress = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Remote host's `idr.connectivity.workspaceAddress`, to find it as a local or lab VM.";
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
        description = "WireGuard peers hosting other host members.";
      };
    };
    clusters = mkOption {
      default = {};
      description = "etcd clusters that this machine administers, keyed by cluster name.";
      type = types.attrsOf (types.submodule {options = {inherit rbac;};});
    };
    proxy = mkOption {
      default = {};
      description = "Local gRPC proxies, exposed at <name>.etcd.internal:1023.";
      type = types.attrsOf (types.submodule {
        options = {
          inherit endpoints caCert caBundle;
          package =
            package
            // {
              default = pkgs.callPackage ./etcd-proxy/package.nix {};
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
