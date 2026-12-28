top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkDefault mkOption types;
  inherit (top.idr-lib) isSecret normalizeHost secretFrom;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  instance = "ntfy-${unit}";
  cfg = config.idr.ntfy;
  inherit (cfg) settings s3;
  db = cfg.postgresql;
  clients = config.idr.postgresql-client or {};
  url = settings.database-url or null;
  postgres = url != null && url != "";
  attachments = settings.attachment-cache-dir or null;
  local = !postgres || (lib.isString attachments && attachments != "" && !lib.hasPrefix "s3://" attachments);
  state = "/var/lib/${instance}";
  urlSecret = scheme: user: password: destination:
    secretFrom "svc-${unit}--ntfy-${scheme}" {
      secrets = lib.optionalAttrs (password != null) {PASSWORD = password;};
      exec = pkgs.writers.writeNu "ntfy-${scheme}" ''
        let user = ${builtins.toJSON user} | url encode --all
        let password = ${
          if password == null
          then "''"
          else ''":" + ($env.PASSWORD | str replace --regex '\r?\n$' "" | url encode --all)''
        }
        ${builtins.toJSON "${scheme}://"} + $user + $password + "@" + ${builtins.toJSON destination} | save $env.out
      '';
    };
  pgHost = normalizeHost db.host;
  pgDestination = "${pgHost}:${toString db.port}/${lib.escapeURL db.database}?sslmode=${db.sslmode}";
  s3Destination =
    s3.bucket
    + lib.optionalString (s3.prefix != "") "/${lib.escapeURL s3.prefix}"
    + "?region=${lib.escapeURL s3.region}"
    + lib.optionalString (s3.endpoint != null) "&endpoint=${lib.escapeURL s3.endpoint}"
    + lib.optionalString s3.disableHttp2 "&disable_http2=true";
in {
  _class = "service";
  key = toString ./storage.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "PostgreSQL accepts a single password per role. Move ntfy ${unit} to a second login before retiring the first."
      (lib.filter top.idr-lib.rotatingPassword [db.password or null]))
  ];

  options.idr.ntfy = {
    postgresql = mkOption {
      default = null;
      description = "Build the PostgreSQL URL for ntfy at runtime. Omit for local SQLite or native settings.database-url.";
      type = types.nullOr (types.submodule ({config, ...}: let
        client =
          if config.client == null
          then {}
          else clients.${config.client} or {};
      in {
        options = {
          client = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Imported IDR PostgreSQL client for connection defaults.";
          };
          host = mkOption {
            type = types.nonEmptyStr;
            default = client.host or "localhost";
            defaultText = lib.literalMD "The client's host or `localhost`.";
            description = "PostgreSQL host name or IP address.";
          };
          port = mkOption {
            type = types.ints.between 1 65535;
            default = client.port or 5432;
            defaultText = lib.literalMD "The client's writer port or `5432`.";
            description = "PostgreSQL writer port.";
          };
          database = mkOption {
            type = types.nonEmptyStr;
            default = client.database or "ntfy";
            defaultText = lib.literalMD "The client's database or `ntfy`.";
            description = "Existing database dedicated to ntfy.";
          };
          user = mkOption {
            type = types.nonEmptyStr;
            default = client.user or "ntfy";
            defaultText = lib.literalMD "The client's role or `ntfy`.";
            description = "PostgreSQL role that owns the ntfy tables.";
          };
          password = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            description = "Password for the database role. Omit with an IDR PostgreSQL client.";
          };
          sslmode = mkOption {
            type = types.enum ["disable" "allow" "prefer" "require" "verify-ca" "verify-full"];
            default =
              if config.client == null
              then "prefer"
              else "disable";
            defaultText = lib.literalMD "`disable` with an IDR PostgreSQL client, otherwise `prefer`.";
            description = "PostgreSQL TLS mode.";
          };
        };
      }));
    };
    s3 = mkOption {
      default = null;
      description = "Build the attachment storage URL at runtime. Give ntfy a dedicated bucket or prefix.";
      type = types.nullOr (types.submodule {
        options = {
          bucket = mkOption {
            type = types.nonEmptyStr;
            description = "Attachment bucket.";
          };
          prefix = mkOption {
            type = types.str;
            default = "";
            description = "Prefix of the attachment objects in the bucket.";
          };
          region = mkOption {
            type = types.nonEmptyStr;
            description = "Region used to sign S3 requests.";
          };
          endpoint = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "S3-compatible endpoint URL, or null for the regional AWS endpoint.";
          };
          disableHttp2 = mkOption {
            type = types.bool;
            default = false;
            description = "Use HTTP/1.1 for the S3 connection.";
          };
          accessKey = mkOption {
            type = types.nonEmptyStr;
            description = "S3 access key ID.";
          };
          secretKey = mkOption {
            type = top.idr-lib.types.secret;
            description = "Secret key corresponding to the S3 access key ID.";
          };
        };
      });
    };
    databaseFile = mkOption {
      type = types.raw;
      readOnly = true;
      internal = true;
      description = "PostgreSQL connection secret for the relay, or null on SQLite.";
    };
  };

  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.stateDirectories) {
      idr.stateDirectories.default = mkIf local "/var/lib/private/${instance}";
    })
    {
      assertions = [
        {
          assertion = db == null || db.client == null || clients ? ${db.client};
          message = "Import the PostgreSQL client named by idr.ntfy.postgresql.client on ${unit}.";
        }
        {
          assertion = !config.idr.mesh.singleton.enable || (config.idr.mesh.enable && postgres);
          message = "The ntfy singleton ${unit} needs an enabled mesh and a shared PostgreSQL database.";
        }
        {
          assertion = !postgres || lib.all (name: lib.elem (settings.${name} or null) [null ""]) ["auth-file" "cache-file" "web-push-file"];
          message = "Omit the SQLite auth-file, cache-file and web-push-file on ${unit} with PostgreSQL.";
        }
        {
          assertion = postgres || !lib.elem settings.auth-file [null ""];
          message = "Give ntfy ${unit} an auth-file or a PostgreSQL database to enforce access controls.";
        }
        {
          assertion = !local || (config.idr.dataDirs.default.path or null) != null;
          message = "Set idr.dataDirs.default.path for ntfy ${unit} to persist local files.";
        }
      ];
      idr.ntfy = {
        settings = lib.mkMerge [
          (lib.optionalAttrs (db != null) {
            database-url = urlSecret "postgres" db.user db.password pgDestination;
          })
          (lib.optionalAttrs (s3 != null) {
            attachment-cache-dir = urlSecret "s3" s3.accessKey s3.secretKey s3Destination;
          })
          {
            auth-file = mkDefault (
              if postgres
              then null
              else "${state}/user.db"
            );
            cache-file = mkDefault (
              if postgres
              then null
              else "${state}/cache.db"
            );
            web-push-file = mkDefault (
              if postgres || (settings.web-push-public-key or null) == null
              then null
              else "${state}/webpush.db"
            );
          }
        ];
        databaseFile =
          if !postgres
          then null
          else if isSecret url
          then url
          else secretFrom "svc-${unit}--ntfy-postgres" {template = url;};
      };
      idr.secrets-used = lib.filter lib.isAttrs [(db.password or null) (s3.secretKey or null)];
      systemd.service.serviceConfig = mkIf local {
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        WorkingDirectory = state;
      };
    }
  ];
}
