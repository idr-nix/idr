# Two workers record the same publisher while one drains. A segment uploaded
# by the second must still play after that worker disappears.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    tone = import ../../livekit/checks/tone.nix guest;
    rotated = builtins.hashString "sha256" "rotated-recorder";
    publisherId = "999999999999";
  in {
    checks.livekit-egress = pkgs.testers.runNixOSTest ({
      nodes,
      egress,
      meshFixture,
      ...
    }: let
      inherit (egress) value mediaId recorderId;
      psk = value meshFixture.psk;
      storage = nodes.alpha.system.services.objects.idr.rustfs;
      operator = nodes.alpha.system.services.media.idr.secrets.operator;
    in {
      name = "livekit-egress";
      imports = [
        (lib.modules.importApply ./fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      nodes = lib.mkMerge [
        {
          alpha = {
            environment.systemPackages = [top.self.packages.${guest.stdenv.hostPlatform.system}.idr-rustfs-cli];
            system.services.objects = {
              imports = [top.self.modules.service.rustfs];
              idr.mesh.id = "777777777777";
              idr.dataDirs.default.path = "/srv/objects";
              idr.rustfs = {
                accessKey = "public-test-root";
                secretKey = value "public-root-password";
                buckets.calls = {};
                clients.audio = {
                  meshId = recorderId;
                  inherit psk;
                  keys.microphone = value "public-test-microphone";
                  policies = ["readwrite"];
                };
              };
            };
            system.services.media.idr.mesh.peers.${publisherId} = {
              inherit psk;
              inbound = {
                api = {
                  proto = "tcp";
                  port = 7880;
                };
                audio = {
                  proto = "udp";
                  port = 7882;
                };
              };
            };
            system.services.publisher = {
              imports = [nodes.alpha.system.services.media.idr.mesh.peers.${publisherId}.module];
              process.argv = [
                (lib.getExe guest.livekit-cli)
                "--url"
                "ws://${mediaId}.mesh:7880"
                "--api-key"
                "operator"
                "room"
                "join"
                "--identity"
                "speaker"
                "--publish"
                tone
                "studio"
              ];
              idr.secrets.environment.secrets.LIVEKIT_API_SECRET = operator;
              systemd.service = {
                wantedBy = lib.mkOverride 900 [];
                environment.HOME = "/tmp";
                serviceConfig = {
                  DynamicUser = true;
                  EnvironmentFile = nodes.alpha.system.services.publisher.idr.secrets.environment.path;
                  RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
                };
              };
            };
            specialisation.rotated.configuration.system.services.media.idr.livekit.clients.recorder.apiSecret = value rotated;
          };
        }
        (lib.genAttrs ["beta" "gamma"] (_: {
          system.services.recorder = {config, ...}: let
            s3 = config.idr.rustfs-client.audio;
          in {
            imports = [storage.clients.audio.module];
            idr.dataDirs.default.path = "/srv/recordings";
            idr.livekit-egress.settings = {
              storage.s3 = {
                inherit (s3) endpoint region;
                access_key = s3.accessKey;
                secret = s3.secretKey;
                bucket = "calls";
                force_path_style = true;
              };
              backup.prefix = "/var/lib/livekit-egress-recorder/backup";
            };
          };
          specialisation.rotated.configuration.system.services.recorder.idr.secrets.livekit-recorder = lib.mkForce (value rotated);
        }))
      ];

      testScript = ''
        ${meshFixture.script}
        ${egress.script}
        deploy = "/run/booted-system/specialisation/rotated/bin/switch-to-configuration test"
        metrics = recorder_ns + "curl -gfsS 'http://[::1]:6790/metrics'"
        busy = metrics + " | grep -E '^livekit_egress_requests[{].* 1$'"
        invocation = "systemctl show -P InvocationID recorder"
        fetch = "idr-rustfs-cli objects rc object show rustfs/calls/"

        def record(**output):
            job = rpc("StartRoomCompositeEgress", {"room_name": "studio", "audio_only": True, **output})["egress_id"]
            info = wait_for_egress(job, "EGRESS_ACTIVE")
            assert info["source_type"] == "EGRESS_SOURCE_TYPE_SDK", info
            return job

        def stop(job):
            rpc("StopEgress", {"egress_id": job})
            return wait_for_egress(job)

        start()
        with subtest("two workers share the store and accept jobs with the old API secret"):
            alpha.wait_until_succeeds(
                "idr-rustfs-cli objects rc admin user info rustfs microphone --json | jq -e '.policies == [\"readwrite\"]'",
                timeout=timedelta(seconds=90),
            )
            published = inside("jq -er .value.keys.recorder /run/idr-mesh/shared/${mediaId}/livekit-keys.json", "recorder")
            beta.wait_until_succeeds(published, timeout=timedelta(seconds=60))
            old = beta.succeed(published).strip()
            alpha.succeed(deploy)
            beta.wait_until_succeeds(f"test $({published}) != {old}", timeout=timedelta(seconds=60))
            new = beta.succeed(published).strip()
            alpha.succeed("systemctl start publisher.service")
            alpha.wait_until_succeeds(api + "room participants list studio | grep 'speaker (ACTIVE).*tracks: 1'", timeout=timedelta(seconds=45))
            file_job = record(file_outputs=[{"file_type": "OGG", "filepath": "voice.ogg"}])
            holder, other = (beta, gamma) if beta.execute(busy)[0] == 0 else (gamma, beta)
            holder.succeed(busy)
            other.fail(busy)

        with subtest("the key rotation drains the file recorder while its peer starts a segmented recording"):
            # A crash may leave recoverable media alongside stale IPC sockets.
            scratch = "/var/lib/private/livekit-egress-recorder-scratch"
            ipc = holder.succeed(f"dirname {scratch}/NE_*/service_ipc.sock").strip()
            interrupted = scratch + "/EG_interrupted/voice.ogg"
            holder.succeed(
                f"test -S {ipc}/service_ipc.sock",
                f"mkdir {scratch}/EG_interrupted",
                f"cp ${tone} {interrupted}",
                f"chown -R --reference={scratch} {scratch}/EG_interrupted",
            )
            previous = holder.succeed(invocation).strip()
            holder.succeed("systemd-run --remain-after-exit --unit=rotate " + deploy)
            holder.wait_until_succeeds(metrics + " | grep -E '^livekit_egress_is_terminating[{].* 1$'", timeout=timedelta(seconds=60))
            holder.succeed(metrics + " | grep -E '^livekit_egress_is_disabled[{].* 1$'")
            record(segment_outputs=[{
                "protocol": "HLS_PROTOCOL",
                "filename_prefix": "voice",
                "playlist_name": "stream.m3u8",
                "segment_duration": 2,
            }])
            other.succeed(busy)
            alpha.wait_until_succeeds(fetch + "stream.m3u8 | grep -E '^voice.*[.]ts$'", timeout=timedelta(seconds=40))
            assert holder.succeed(invocation).strip() == previous
            holder.succeed(busy)
            assert not stop(file_job)["backup_storage_used"]
            holder.wait_for_unit("rotate.service")
            holder.wait_until_succeeds(
                f"test $({invocation}) != {previous} && jq -e .ready /run/idr-mesh-readiness/recorder/status.json",
                timeout=timedelta(seconds=60),
            )
            holder.succeed(
                inside(f"jq -e '.api_key == \"{new}\"' /run/idr-livekit-egress-recorder/egress.json", "recorder"),
                f"test ! -e {ipc}",
                f"cmp ${tone} {interrupted}",
            )
            alpha.succeed(fetch + "voice.ogg > /tmp/voice.ogg")
            assert_tone(alpha, "/tmp/voice.ogg", 440, seconds=3)

        with subtest("completed segments survive loss of the host recording them"):
            other.crash()
            playlist = alpha.succeed(fetch + "stream.m3u8")
            first_segment = next(line for line in playlist.splitlines() if line.endswith(".ts"))
            alpha.succeed(fetch + shlex.quote(first_segment) + " > /tmp/segment.ts")
            assert_tone(alpha, "/tmp/segment.ts", 440)

        with subtest("the survivor records another job and keeps the file locally when RustFS is unreachable"):
            recovered = record(file_outputs=[{"file_type": "OGG", "filepath": "recovered.ogg"}])
            holder.succeed(
                busy,
                recorder_ns + "nft add table inet outage",
                recorder_ns + "nft 'add chain inet outage output { type filter hook output priority -50; }'",
                recorder_ns + "nft 'add rule inet outage output tcp dport 9000 reject with tcp reset'",
            )
            holder.sleep(duration=timedelta(seconds=5))
            assert stop(recovered)["backup_storage_used"]
            holder.succeed(recorder_ns + "nft delete table inet outage")
            alpha.fail(fetch + "recovered.ogg")
            assert_tone(holder, "/srv/recordings/data/backup/recovered.ogg", 440)
      '';
    });
  };
}
