# The README's Authelia configurations, with the deployment's secrets given
# by the caller: `secret name` returns a secret reference or source.
{secret}: let
  user = name: groups: {
    displayname = name;
    email = "${name}@example.test";
    inherit groups;
    password = secret "${name}-hash";
  };
  users = {
    alice = user "alice" ["admins"];
    bob = user "bob" ["staff"];
    carol = user "carol" [];
  };
in {
  # One instance, its users declared one by one, its state in SQLite.
  file = {
    idr.authelia = {
      secrets."storage.encryption_key" = secret "storage-key";
      inherit users;
      settings = {
        session.cookies = [
          {
            domain = "example.test";
            authelia_url = "https://auth.example.test";
            default_redirection_url = "https://app.example.test";
          }
        ];
        access_control = {
          default_policy = "deny";
          # The first rule that matches a request decides.
          rules = [
            {
              domain = ["app.example.test"];
              resources = ["^/public(/.*)?$"];
              policy = "bypass";
            }
            {
              domain = ["app.example.test"];
              resources = ["^/admin"];
              subject = ["group:admins"];
              policy = "two_factor";
            }
            {
              domain = ["app.example.test"];
              resources = ["^/admin"];
              policy = "deny";
            }
            {
              domain = ["app.example.test"];
              subject = ["group:admins" "group:staff"];
              policy = "one_factor";
            }
          ];
        };
      };
    };
  };

  # Users and groups from IDR LDAP over the mesh.
  ldap = {config, ...}: let
    directory = config.idr.ldap-client.authelia;
  in {
    idr.authelia = {
      settings.password_policy.standard = {
        enabled = true;
        min_length = 15;
      };
      secrets = {
        "storage.encryption_key" = secret "storage-key";
      };
      settings = {
        session.cookies = [
          {
            domain = "example.test";
            authelia_url = "https://auth.example.test";
          }
        ];
        access_control = {
          default_policy = "deny";
          rules = [
            {
              domain = ["app.example.test"];
              subject = ["group:admins"];
              policy = "one_factor";
            }
          ];
        };
        authentication_backend = {
          password_reset.disable = true;
          password_change.disable = false;
          ldap = {
            implementation = "custom";
            inherit (directory) address;
            base_dn = directory.baseDN;
            additional_users_dn = "ou=users";
            additional_groups_dn = "ou=groups";
            user = directory.bindDN;
            password = directory.password;
            users_filter = "(&({username_attribute}={input})(objectClass=inetOrgPerson))";
            groups_filter = "(&(uniqueMember={dn})(objectClass=groupOfUniqueNames))";
            group_search_mode = "filter";
            attributes = {
              username = "uid";
              display_name = "cn";
              mail = "mail";
              member_of = "memberOf";
              group_name = "cn";
            };
          };
        };
      };
    };
  };

  # The OpenID Connect provider, with a client for agentgateway.
  oidc = {config, ...}: {
    # Secrets in the settings are references, to secrets of the service.
    idr.secrets = {
      oidc-jwk = secret "oidc-jwk";
      agentgateway-client-digest = secret "agentgateway-client-digest";
    };
    idr.authelia = {
      secrets = {
        "storage.encryption_key" = secret "storage-key";
        "identity_providers.oidc.hmac_secret" = secret "oidc-hmac";
      };
      inherit users;
      settings = {
        session.cookies = [
          {
            domain = "example.test";
            authelia_url = "https://auth.example.test";
          }
        ];
        access_control.default_policy = "one_factor";
        identity_providers.oidc = {
          jwks = [
            {
              key_id = "main";
              key = config.idr.secrets.oidc-jwk;
            }
          ];
          authorization_policies.operators = {
            default_policy = "deny";
            rules = [
              {
                subject = "group:admins";
                policy = "one_factor";
              }
            ];
          };
          clients = [
            {
              client_id = "agentgateway";
              client_name = "agentgateway";
              client_secret = config.idr.secrets.agentgateway-client-digest;
              authorization_policy = "operators";
              redirect_uris = ["https://gateway.example.test/oauth/callback"];
              scopes = ["openid" "profile" "email" "groups"];
              require_pkce = true;
              pkce_challenge_method = "S256";
              consent_mode = "implicit";
              token_endpoint_auth_method = "client_secret_basic";
            }
            {
              client_id = "public";
              public = true;
              client_secret = "";
              authorization_policy = "one_factor";
              redirect_uris = ["https://public.example.test/callback"];
              scopes = ["openid"];
              require_pkce = true;
              pkce_challenge_method = "S256";
              token_endpoint_auth_method = "none";
            }
          ];
        };
      };
    };
  };

  # Shared storage and sessions for several instances.
  shared = {
    idr.authelia = {
      secrets = {
        "storage.encryption_key" = secret "storage-key";
        "storage.postgres.password" = secret "postgres-password";
        "session.secret" = secret "session-secret";
        "session.redis.password" = secret "redis-password";
      };
      inherit users;
      settings = {
        session = {
          cookies = [
            {
              domain = "example.test";
              authelia_url = "https://auth.example.test";
            }
          ];
          redis = {
            host = "dddddddddddd.mesh";
            port = 6379;
          };
        };
        storage.postgres = {
          address = "tcp://eeeeeeeeeeee.mesh:5432";
          database = "authelia";
          username = "authelia";
        };
        access_control.default_policy = "one_factor";
      };
    };
  };
}
