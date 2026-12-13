# Proxy credentials never enter the listener configuration. Each client
# receives only its first password, while the gateway accepts all of them.
{
  lib,
  service,
  pkgs,
}: let
  hash = s: builtins.hashString "sha256" s;
  make = id: grant: namespace: let
    key = hash (builtins.toJSON [service.idr.network.namespace id grant.port namespace]);
    unit = "forward-${builtins.substring 0 16 key}";
    byte = n: toString (lib.fromHexString (builtins.substring n 2 key));
    address = "127.254.${byte 0}.${byte 2}";
    port = toString grant.port;
    script = ''
      let password = $env.PASSWORD | str trim --right --char "\n"
      let user = $"idr-($password | hash sha256 | str substring 0..15)"
      $"http://($user):($password | url encode --all)@${address}:${port}"
    '';
    excluded = lib.concatStringsSep "," (service.idr.network.transparentHosts.${namespace} or []);
    credentials = {
      "${unit}-url" = {
        secrets.PASSWORD = lib.head grant.passwords;
        exec = pkgs.writers.writeNu "forward-proxy-url" script;
      };
      "${unit}-environment" = {
        secrets.PASSWORD = lib.head grant.passwords;
        exec = pkgs.writers.writeNu "forward-proxy-environment" ''
          let url = do { ${script} }
          let excluded = ${builtins.toJSON excluded}
          [http_proxy https_proxy HTTP_PROXY HTTPS_PROXY] | each {|variable| $"($variable)=($url)" }
          | append [$"no_proxy=($excluded)" $"NO_PROXY=($excluded)"]
          | str join "\n"
        '';
      };
    };
  in {
    exposed = {
      inherit address;
      url = service.idr.secrets."${unit}-url";
      environment = service.idr.secrets."${unit}-environment";
    };
    config = {
      idr.network.links.${namespace}.proxies.${unit} = {
        listenOnPeer = true;
        listen = "${address}:${port}";
        target = "${id}.mesh:${port}";
      };
      idr.secrets = lib.mkIf (grant.passwords != []) credentials;
    };
  };
in {
  endpoints = id: grant: lib.genAttrs grant.exposeTo (ns: (make id grant ns).exposed);
  config = grants: let
    listeners = lib.concatMap (g: map (ns: (make g.id g.proxy ns).config.idr) g.proxy.exposeTo) grants;
  in {
    idr.network.links = lib.mkMerge (map (client: client.network.links) listeners);
    idr.secrets = lib.mkMerge (map (client: client.secrets) listeners);
  };
}
