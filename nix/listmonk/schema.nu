# Hold a session lock around the native installer and migrator. The
# installer's --idempotent tests only for "settings", but it drops all
# application tables and types if that one table is missing.
const setup = r#'
\setenv PGSYSCONFDIR
SELECT pg_advisory_lock(hashtextextended('listmonk-schema', 0));
SELECT NOT EXISTS (
  SELECT FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
  WHERE n.nspname = ANY (current_schemas(false))
) AS fresh \gset
\if :fresh
  \if :install
    \! listmonk --config "$IDR_CONFIG" --yes --install --idempotent
    \if :SHELL_ERROR
      DO $$ BEGIN RAISE EXCEPTION 'listmonk installation failed'; END $$;
    \endif
    UPDATE settings SET value = 'false'::jsonb WHERE key = 'app.check_updates';
  \else
    DO $$ BEGIN RAISE EXCEPTION 'An empty listmonk database needs manageSchema and an initial admin'; END $$;
  \endif
\else
  SELECT 1 FROM lists, subscribers, subscriber_lists, templates, campaigns WHERE false;
  SELECT jsonb_typeof(value) = 'array' AND value->>-1 ~ '^v[0-9]+\.[0-9]+\.[0-9]+$'
    AND string_to_array(substr(value->>-1, 2), '.')::int[] <= string_to_array(:'version', '.')::int[] AS compatible
  FROM settings WHERE key = 'migrations' \gset
  \if :compatible
  \else
    DO $$ BEGIN RAISE EXCEPTION 'Missing listmonk migration version or schema newer than server'; END $$;
  \endif
  \if :manage
    \! listmonk --config "$IDR_CONFIG" --yes --upgrade
    \if :SHELL_ERROR
      DO $$ BEGIN RAISE EXCEPTION 'listmonk upgrade failed'; END $$;
    \endif
  \endif
\endif
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM users WHERE type = 'user') THEN
    RAISE EXCEPTION 'Refusing to expose listmonk first-user setup. Restore or initialize an administrator.';
  END IF;
END $$;
'#

def main [cfg: path, version: string, manage: bool, username?: string] {
  postgres $cfg
  $env.IDR_CONFIG = $cfg
  let install = $manage and $username != null
  if $install {
    let password = open --raw ($env.CREDENTIALS_DIRECTORY | path join initial-admin)
      | decode utf-8 | str replace --regex '\r?\n$' ''
    if ($password | str length --utf-8-bytes) not-in 8..72 or $password != ($password | str trim) {
      error make {msg: "Choose a listmonk administrator password of 8–72 bytes without leading or trailing whitespace."}
    }
    $env.LISTMONK_ADMIN_USER = $username
    $env.LISTMONK_ADMIN_PASSWORD = $password
  }
  # Setting this would make listmonk print a newly created API token.
  hide-env -i LISTMONK_ADMIN_API_USER
  $setup | ^psql -XwqAt -v ON_ERROR_STOP=1 -v $"version=($version)" -v $"manage=($manage)" -v $"install=($install)" --dbname $env.PG_EXTRA
}
