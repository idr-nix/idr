{
  lib,
  unit,
  settings,
}: key: default: let
  minimum =
    if lib.hasPrefix "CLUSTER_" key
    then 1024
    else 1;
  value = settings.${key} or default;
  number =
    if lib.isString value && builtins.match "[0-9]+" value != null
    then lib.toIntBase10 value
    else value;
  port =
    if (number == "" && minimum == 1) || (number == 0 && key == "GO_PROFILING_PORT")
    then default
    else number;
in
  assert lib.assertMsg (lib.isInt port && port >= minimum && port <= 65535) "idr.weaviate.settings.${key} of ${unit} must be a port from ${toString minimum} to 65535."; port
