# Both workers use the same LiveKit service and Redis bus, with separate
# namespaces for each service and a managed key for the workers.
{top}: {
  config,
  lib,
  meshFixture,
  ...
}: let
  pkgs = config.node.pkgs;
  lk = lib.getExe pkgs.livekit-cli;
  mediaId = "444444444444";
  ingestId = "555555555555";
  value = text: {exec = "printf %s ${lib.escapeShellArg text}";};
  psk = value meshFixture.psk;
  operator = builtins.hashString "sha256" "public-operator";
  store = config.nodes.alpha.system.services.store.idr.valkey;
  media = config.nodes.alpha.system.services.media.idr.livekit;
  redis = db: {
    address = "${db.host}:${toString db.port}";
    username = db.user;
    password = db.password;
  };
in {
  imports = [
    (lib.modules.importApply ../../mesh/checks/fixture.nix {
      inherit top;
      gamma = true;
    })
  ];
  defaults.virtualisation = {
    memorySize = lib.mkForce 3072;
    cores = lib.mkForce 4;
  };
  nodes = lib.mkMerge [
    {
      alpha = {
        system.services.store = {
          imports = [top.self.modules.service.valkey];
          idr.mesh.id = "666666666666";
          idr.dataDirs.default.path = "/srv/store";
          idr.valkey.clients =
            lib.mapAttrs (name: meshId: {
              inherit meshId psk;
              passwords = [(value "public-${name}-password")];
            }) {
              media = mediaId;
              ingest = ingestId;
            };
        };
        system.services.media = {config, ...}: {
          imports = [top.self.modules.service.livekit store.clients.media.module];
          idr.mesh.id = mediaId;
          idr.secrets.operator = value operator;
          idr.livekit = {
            settings = {
              redis = redis config.idr.valkey-client.media;
              keys.operator = config.idr.secrets.operator;
              prometheus.port = 6789;
              ingress.whip_base_url = lib.mkDefault "http://ingest.test/whip";
            };
            clients.ingest = {
              inherit psk;
              meshId = ingestId;
              apiSecret = lib.mkDefault (value (builtins.hashString "sha256" "public-ingest"));
            };
          };
        };
      };
    }
    (lib.genAttrs ["beta" "gamma"] (_: {
      system.services.ingest = {config, ...}: let
        client = config.idr.livekit-client.ingest;
      in {
        imports = [
          top.self.modules.service.livekit-ingress
          media.clients.ingest.module
          store.clients.ingest.module
        ];
        idr.mesh.id = ingestId;
        idr.livekit-ingress = {
          replicas = {
            enable = true;
            inherit psk;
          };
          settings = {
            api_key = client.apiKey;
            api_secret = client.apiSecret;
            ws_url = client.wsUrl;
            redis = redis config.idr.valkey-client.ingest;
            prometheus_port = 6790;
          };
        };
      };
    }))
  ];
  _module.args.ingress = {
    inherit mediaId ingestId psk value;
    script = ''
      import shlex

      workers = [beta, gamma]
      media_ns = "nsenter --net=/run/idr-mesh-netns/media/namespace "
      ingest_ns = "nsenter --net=/run/idr-mesh-netns/ingest/namespace "
      operator = "${lk} --api-key operator --api-secret ${operator}"
      api = media_ns + operator + " --url http://127.0.0.1:7880 "

      def start():
          start_all()
          alpha.wait_for_unit("media.service")
          alpha.wait_until_succeeds(api + "room list", timeout=60)
          alpha.succeed(
              "LK_NO_SKILLS_PROMPT=1 " + operator
              + " token create --ingress --valid-for 1h --token-only > /tmp/ingress-token"
          )
          for machine in workers:
              machine.wait_for_unit("ingest.service")
              machine.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/ingest/status.json", timeout=60)

      def address(machine):
          device = json.loads(machine.succeed("ip -n idr-mesh-ingest -j -6 addr show dev idr-mesh scope global"))[0]
          return next(info["local"] for info in device["addr_info"] if info["prefixlen"] == 128)

      def rpc(method, data, expected=200):
          body, status = alpha.succeed(
              media_ns + "curl -sS --max-time 60 -w '\\n%{http_code}' -H 'Content-Type: application/json' "
              + """-H "Authorization: Bearer $(cat /tmp/ingress-token)" """
              + f"-d {shlex.quote(json.dumps(data))} http://127.0.0.1:7880/twirp/livekit.Ingress/{method}"
          ).rsplit("\n", 1)
          assert int(status) == expected, (method, status, body)
          return json.loads(body)

      def watch(room):
          alpha.succeed(
              f"systemd-run --unit=listen-{room} --setenv=HOME=/tmp {media_ns}{operator} "
              f"--url ws://127.0.0.1:7880 room join --identity listener --auto-subscribe {room}"
          )
          alpha.wait_until_succeeds(api + f"room participants list {room} | grep 'listener (ACTIVE)'", timeout=30)

      def subscribed(room, identity, kind):
          alpha.wait_until_succeeds(
              f"journalctl -u listen-{room} --grep 'track subscribed.*{kind}.*{identity}'", timeout=45
          )

      def check_logs(*keys):
          for machine in workers:
              log = machine.succeed("journalctl -u ingest --no-pager")
              for key in keys:
                  assert key and key not in log, "Ingress logged a publishing credential"
    '';
  };
}
