# A generator that writes its inputs as a systemd EnvironmentFile.
{
  pkgs,
  lib,
  names,
  trim ? false,
}: ''
  ${pkgs.jq}/bin/jq -rn \
    '$ARGS.positional[] as $name
      | $name + "=\"" + (
          $ENV[$name]${lib.optionalString trim ''| sub("\n+$"; "")''}
          | split("\\") | join("\\\\")
          | split("\"") | join("\\\"")
        ) + "\""' \
    --args ${lib.escapeShellArgs names}
''
