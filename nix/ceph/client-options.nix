# What a service declares for the Ceph clusters that it uses.
top: {lib, ...}: let
  inherit (lib) mkOption types;
in {
  _class = "service";
  key = toString ./client-options.nix;

  options.idr.ceph-client = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        conf = mkOption {
          type = types.path;
          readOnly = true;
          description = "The cluster's ceph.conf for this service.";
        };
        entity = mkOption {
          type = types.str;
          readOnly = true;
          description = "The cephx entity that the service is.";
        };
        meshId = mkOption {
          type = types.str;
          readOnly = true;
          description = "The mesh ID of the cluster's service.";
        };
        settings = mkOption {
          type = types.attrsOf (types.attrsOf types.anything);
          readOnly = true;
          internal = true;
          description = "The sections of the cluster's ceph.conf that the client reads.";
        };
        static = mkOption {
          type = types.path;
          readOnly = true;
          internal = true;
          description = "The part of ceph.conf that the service's configuration sets.";
        };
        awaited = mkOption {
          type = types.bool;
          default = false;
          internal = true;
          description = "Whether the service's own program waits for ceph.conf, so that its start does not.";
        };
        generation = mkOption {
          type = types.str;
          readOnly = true;
          internal = true;
          description = "Changes with the settings in ceph.conf that concern the entity.";
        };
        keyring = mkOption {
          type = top.idr-lib.types.secret;
          readOnly = true;
          description = "The secret with the entity's keyring.";
        };
        rgwKey = mkOption {
          type = types.functionTo (types.nullOr top.idr-lib.types.secretSource);
          internal = true;
          readOnly = true;
          description = "The S3 key source for a gateway client, or null if the user lacks that key or the bucket is undeclared in the user's tenant.";
        };
        rbd = {
          deviceAllow = mkOption {
            type = types.listOf types.str;
            internal = true;
            readOnly = true;
            description = "Systemd DeviceAllow entries for consumers of raw RBD images.";
          };
          directory = mkOption {
            type = types.path;
            readOnly = true;
            description = "Where the mapped images' devices are: the image `<pool>/<image>` as `<directory>/<pool>/<image>`.";
          };
          maps = mkOption {
            type = types.attrsOf (types.submodule {
              options.perInstanceSize = mkOption {
                type = types.nullOr (types.strMatching "[1-9][0-9]*[MGT]");
                default = null;
                example = "20G";
                description = ''
                  Initial size of an exclusive image per named mesh instance.
                  The map's last component names the volume within the instance.
                  Changing this size leaves existing images intact. With null
                  the map uses the named image or snapshot as given.
                '';
              };
              options.options = mkOption {
                type = types.listOf (types.strMatching "[A-Za-z0-9_=.:-]+");
                default = [];
                example = ["osd_request_timeout=120"];
                description = "Options of the kernel's RBD client for this image, as `rbd device map --options`.";
              };
              options.mount = mkOption {
                type = types.nullOr (types.submodule {
                  options = {
                    path = mkOption {
                      type = types.path;
                      example = "/var/lib/my-app";
                      description = "Where the image's filesystem is mounted on the host.";
                    };
                    fsType = mkOption {
                      type = types.enum ["ext4" "xfs"];
                      default = "ext4";
                      description = "The filesystem. It is made on an image that holds nothing; an image with other data is refused.";
                    };
                    options = mkOption {
                      type = types.listOf (types.strMatching "[A-Za-z0-9_=.:/-]+");
                      default = [];
                      example = ["noatime"];
                      description = "Mount options.";
                    };
                  };
                });
                default = null;
                description = "A filesystem on the image, and where it is mounted.";
              };
            });
            default = {};
            example = lib.literalExpression ''{"rbd/vm1" = {};}'';
            description = "RBD images that the kernel maps for the service, as `<pool>/<image>` or `<pool>/<namespace>/<image>`, with `@<snapshot>` after it for a snapshot, which is mapped for reading only. On one machine an image or a snapshot is mapped by one service, and a second one is refused.";
          };
        };
        mounts = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              fs = mkOption {
                type = types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
                description = "The CephFS filesystem.";
              };
              directory = mkOption {
                type = types.strMatching "/[A-Za-z0-9._/-]*";
                default = "/";
                description = "The directory of the filesystem to mount.";
              };
              subvolume = mkOption {
                type = types.nullOr (types.submodule {
                  options = {
                    group = mkOption {
                      type = types.nullOr (types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*");
                      default = null;
                      description = "The subvolume's group, if it is in one.";
                    };
                    name = mkOption {
                      type = types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
                      description = "The subvolume's name.";
                    };
                  };
                });
                default = null;
                example = {
                  group = "tenants";
                  name = "one";
                };
                description = "A subvolume of the filesystem to mount, in place of `directory`: its data directory, which Ceph names. The client's capabilities are for `/volumes/<group>/<name>`, or `/volumes/_nogroup/<name>` without a group.";
              };
              options = mkOption {
                type = types.listOf (types.strMatching "[A-Za-z0-9_=.:/-]+");
                default = ["ms_mode=prefer-crc"];
                description = "Mount options of the kernel's CephFS client.";
              };
              quota = {
                max_bytes = mkOption {
                  type = types.nullOr (types.either (types.strMatching "[1-9][0-9]*[MGT]") (types.enum ["unlimited"]));
                  default = null;
                  example = "100G";
                  description = "The most that the mounted directory holds, in mebibytes, gibibytes or tebibytes; `\"unlimited\"` removes its bound, and null leaves it as it is. The client sets it, and needs `p` among its capabilities of the metadata servers, as `allow rwp`.";
                };
                max_files = mkOption {
                  type = types.nullOr (types.either types.ints.positive (types.enum ["unlimited"]));
                  default = null;
                  description = "The most files and directories that the mounted directory holds; `\"unlimited\"` removes its bound, and null leaves it as it is.";
                };
              };
            };
          });
          default = {};
          example = lib.literalExpression ''{"/var/lib/my-app/shared".fs = "data";}'';
          description = "CephFS mounts for the service, by their paths on the host.";
        };
      };
    });
    default = {};
    description = "The Ceph clusters that the service uses, by the names of its clients in them.";
  };

  options.idr.ceph-rgw-client = mkOption {
    default = {};
    description = "S3 connections supplied by imported RADOS gateway client modules.";
    type = types.attrsOf (types.submodule ({config, ...}: let
      output = type: description:
        mkOption {
          inherit type description;
          readOnly = true;
        };
    in {
      options = {
        host = output types.str "The mesh DNS name of the gateway.";
        port = output types.port "The gateway's S3 port.";
        tls = output types.bool "Whether the gateway's selected frontend uses TLS.";
        address = output types.str "The S3 host and port without the scheme.";
        endpoint = output types.str "The S3 URL including the scheme and port.";
        bucket = output types.str "The selected bucket's name.";
        accessKey = output types.str "The S3 access key ID.";
        secretKey = output top.idr-lib.types.secret "The selected S3 secret key on this application's machine.";
        onChange = mkOption {
          type = types.enum ["restart" "reload" "none"];
          default = "restart";
          description = "How the application picks up a changed secret key. Use reload if it rereads the file on reload, or none if it reads it at each use.";
        };
      };
      config = {
        address = "${config.host}:${toString config.port}";
        endpoint = "http${lib.optionalString config.tls "s"}://${config.address}";
      };
    }));
  };
}
