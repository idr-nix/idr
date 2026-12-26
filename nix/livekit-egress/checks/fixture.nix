# The API and Valkey run on alpha. Each recorder receives jobs from Valkey
# and joins rooms over the same mesh as an ordinary LiveKit client.
{
  top,
  gamma ? false,
}: {
  lib,
  config,
  meshFixture,
  ...
}: let
  pkgs = config.node.pkgs;
  lk = lib.getExe pkgs.livekit-cli;
  mediaId = "444444444444";
  recorderId = "555555555555";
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
  hosts = ["beta"] ++ lib.optional gamma "gamma";
in {
  imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top gamma;})];
  nodes = lib.mkMerge [
    {
      alpha = {
        virtualisation.memorySize = lib.mkForce 3072;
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
              recorder = recorderId;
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
            };
            clients.recorder = {
              meshId = recorderId;
              inherit psk;
              apiSecret = lib.mkDefault (value (builtins.hashString "sha256" "public-recorder"));
            };
          };
        };
      };
    }
    (lib.genAttrs hosts (_: {
      virtualisation = {
        memorySize = lib.mkForce 4096;
        cores = lib.mkForce 4;
      };
      system.services.recorder = {config, ...}: let
        client = config.idr.livekit-client.recorder;
      in {
        imports = [
          top.self.modules.service.livekit-egress
          media.clients.recorder.module
          store.clients.recorder.module
        ];
        idr.mesh.id = recorderId;
        idr.livekit-egress = {
          replicas = lib.mkIf gamma {
            enable = true;
            inherit psk;
          };
          settings = {
            api_key = client.apiKey;
            api_secret = client.apiSecret;
            ws_url = client.wsUrl;
            redis = redis config.idr.valkey-client.recorder;
            prometheus_port = 6790;
          };
        };
      };
    }))
  ];
  _module.args.egress = {
    inherit mediaId recorderId value;
    script = ''
      import shlex
      from datetime import timedelta

      recorders = [${lib.concatStringsSep ", " hosts}]
      media_ns = "nsenter --net=/run/idr-mesh-netns/media/namespace "
      recorder_ns = "nsenter --net=/run/idr-mesh-netns/recorder/namespace "
      operator = "${lk} --api-key operator --api-secret ${operator}"
      api = media_ns + operator + " --url http://127.0.0.1:7880 "

      def start():
          start_all()
          alpha.wait_for_unit("media.service")
          alpha.wait_until_succeeds(api + "room list", timeout=timedelta(seconds=60))
          alpha.succeed(
              "LK_NO_SKILLS_PROMPT=1 " + operator
              + " token create --egress --valid-for 1h --token-only > /tmp/egress-token"
          )
          for machine in recorders:
              machine.wait_for_unit("recorder.service")
              machine.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/recorder/status.json", timeout=timedelta(seconds=60))

      def rpc(method, data):
          return json.loads(alpha.succeed(
              media_ns + "curl --fail-with-body -sS --max-time 60 -H 'Content-Type: application/json' "
              + """-H "Authorization: Bearer $(cat /tmp/egress-token)" """
              + f"-d {shlex.quote(json.dumps(data))} http://127.0.0.1:7880/twirp/livekit.Egress/{method}"
          ))

      def wait_for_egress(job, status="EGRESS_COMPLETE"):
          info = {}
          def done(_):
              nonlocal info
              info = rpc("ListEgress", {"egress_id": job})["items"][0]
              if info["status"] in ("EGRESS_FAILED", "EGRESS_ABORTED", "EGRESS_LIMIT_REACHED"):
                  raise AssertionError(info)
              return info["status"] == status
          retry(done, timeout=timedelta(seconds=60))
          return info

      def assert_tone(machine, path, expected, seconds=1):
          stats = machine.succeed(
              f"${pkgs.ffmpeg-headless}/bin/ffmpeg -nostdin -v error -i {shlex.quote(path)} -ac 1 -ar 16000 -f s16le - "
              + "| ${pkgs.sox}/bin/sox -t s16 -r 16000 -c 1 - -n stat 2>&1 "
              + "| awk '/Length.*seconds|Rough/ {print $3}'"
          )
          duration, frequency = map(float, stats.split())
          assert duration >= seconds and abs(frequency - expected) < 0.1 * expected, stats
    '';
  };
}
