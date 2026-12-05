{lib}: let
  hex = width: value: lib.fixedWidthString width "0" (lib.toHexString value);
  jsonEscape = value: "\\u${hex 4 value}";
  utf8 = value:
    builtins.fromJSON ''
      "${
        if value < 65536
        then jsonEscape value
        else let
          offset = value - 65536;
          high = offset / 1024;
        in
          jsonEscape (55296 + high) + jsonEscape (56320 + offset - high * 1024)
      }"
    '';
  # Leave the URI unreserved characters as they are. Nix substrings
  # address bytes, so each non-ASCII byte can be taken from a code point
  # whose UTF-8 encoding contains it.
  bytes =
    lib.filter (byte: builtins.match "[A-Za-z0-9._~-]" (utf8 byte) == null) (lib.range 1 127)
    ++ lib.range 128 191
    ++ lib.range 194 223
    ++ lib.range 224 239
    ++ lib.range 240 244;
  sample = byte:
    if byte < 128
    then utf8 byte
    else if byte < 192
    then builtins.substring 1 1 (utf8 byte)
    else if byte < 224
    then builtins.substring 0 1 (utf8 ((byte - 192) * 64))
    else if byte < 240
    then builtins.substring 0 1 (utf8 (lib.max 2048 ((byte - 224) * 4096)))
    else builtins.substring 0 1 (utf8 (lib.max 65536 ((byte - 240) * 262144)));
  component = builtins.replaceStrings (map sample bytes) (map (byte: "%${hex 2 byte}") bytes);
  path = value: lib.replaceStrings ["%2F"] ["/"] (component value);
in {
  inherit component;
  queryValue = value: lib.replaceStrings ["%3A"] [":"] (path value);
  unixStore = socket: "unix://${path socket}";
}
