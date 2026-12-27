{
  config,
  lib,
  ...
}: let
  source = config.psk.source or config.psk;
in {
  options.previousPskSeconds = lib.mkOption {
    type = lib.types.ints.unsigned;
    default =
      if (source.rotationKey or null) != null
      then 172800
      else 86400;
    defaultText = "Two days for a generated PSK, one day otherwise.";
    description = "Seconds for which the member and its clients accept the previous key after the next change of psk. Set to 0 to end access with the old key immediately.";
  };
}
