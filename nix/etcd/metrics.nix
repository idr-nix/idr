lib: {
  default = ports: "http://127.0.0.1:${toString (lib.findFirst (port: !lib.elem port ports) null [2381 2382 2383])}";
  # Only this member can report its own election.
  local = instance: let
    urls = instance.settings.listen-metrics-urls or "";
  in
    lib.findFirst (url: builtins.match "http://127[.]0[.]0[.]1:[0-9]+" url != null) "" (lib.splitString "," (
      if lib.isString urls
      then urls
      else ""
    ));
}
