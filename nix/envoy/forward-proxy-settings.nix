{lib}: let
  inherit (lib) mkOption types;
  message = description: owned:
    mkOption {
      type = types.attrsOf types.json;
      default = {};
      description = ''
        Fields of Envoy's `${description}` for this forward proxy grant, in
        snake_case. The proxy refuses those that carry its routing, address
        filter and TLS, which it sets itself.
      '';
      apply = value: let
        camel = lib.filter (field: lib.toLower field != field) (lib.attrNames value);
        clash = lib.findFirst (path: lib.hasAttrByPath path value) null owned;
      in
        if camel != []
        then throw "Write the forward proxy's ${description} fields in snake_case: ${lib.concatStringsSep ", " camel}."
        else if clash != null
        then throw "The forward proxy owns ${description} field ${lib.concatStringsSep "." clash}."
        else value;
    };
  fields = map lib.singleton;
in {
  options = {
    httpConnectionManager = message "HttpConnectionManager" (fields [
        "@type"
        "route_config"
        "rds"
        "scoped_routes"
        "http_filters"
        "upgrade_configs"
        "codec_type"
        "use_remote_address"
        "skip_xff_append"
        "strip_matching_host_port"
        "strip_any_host_port"
      ]
      ++ [["http_protocol_options" "allow_absolute_url"]]);
    cluster = message "Cluster" (fields [
      "name"
      "type"
      "cluster_type"
      "eds_cluster_config"
      "load_assignment"
      "lb_policy"
      "load_balancing_policy"
      "transport_socket"
      "transport_socket_matches"
      "transport_socket_matcher"
      "typed_extension_protocol_options"
    ]);
    dnsCache = message "DnsCacheConfig" (fields ["name" "resolved_address_filter"]);
  };
}
