# The publisher sends its offer to beta and closes the resource through
# gamma. Media goes to the SFU for passthrough and to beta for transcoding.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    publisherId = "777777777777";
    inherit (pkgs.pkgsLinux) gst_all_1 libnice;
    plugins = lib.makeSearchPath "lib/gstreamer-1.0" (with gst_all_1; [
      (lib.getLib gstreamer)
      gst-plugins-base
      gst-plugins-good
      gst-plugins-bad
      gst-plugins-rs
      (lib.getLib libnice)
    ]);
  in {
    checks.livekit-ingress-whip = pkgs.testers.runNixOSTest ({
      meshFixture,
      ingress,
      ...
    }: let
      inherit (ingress) psk;
    in {
      name = "livekit-ingress-whip";
      imports = [(import ./fixture.nix {inherit top;})];
      nodes = lib.mkMerge [
        {
          alpha.system.services = {
            publisher.idr.mesh = {
              id = publisherId;
              peers.${ingress.mediaId} = {inherit psk;};
              peers.${ingress.ingestId} = {inherit psk;};
            };
            media.idr.mesh.peers.${publisherId} = {
              inherit psk;
              inbound.audio = {
                proto = "udp";
                port = 7882;
              };
            };
          };
        }
        (lib.genAttrs ["beta" "gamma"] (_: {
          system.services.ingest.idr.mesh.peers.${publisherId} = {
            inherit psk;
            inbound = {
              whip = {
                proto = "tcp";
                port = 8080;
              };
              audio = {
                proto = "udp";
                port = 7885;
              };
            };
          };
        }))
      ];
      testScript = ''
        from datetime import timedelta

        ${meshFixture.script}
        ${ingress.script}
        publisher_ns = "nsenter --net=/run/idr-mesh-netns/publisher/namespace "
        invocation = "systemctl show ingest -p InvocationID --value"

        def packets():
            return int(alpha.succeed(
                media_ns + "curl -gfsS 'http://[::1]:6789/metrics'"
                + """ | awk '/^livekit_packet_total[{]/ && /direction="outgoing"/ {n += $NF} END {print n + 0}'"""
            ))

        def state(ingress_id):
            return rpc("ListIngress", {"ingress_id": ingress_id})["items"][0]["state"]

        def publish(unit, url, key):
            alpha.succeed(
                f"systemd-run --unit=publish-{unit} --description=publisher "
                "--setenv=GST_PLUGIN_SYSTEM_PATH_1_0=${plugins} --setenv=GST_REGISTRY_1_0=/tmp/whip-registry "
                f"{publisher_ns}${gst_all_1.gstreamer.bin}/bin/gst-launch-1.0 -q "
                "audiotestsrc is-live=true ! audioconvert ! opusenc ! rtpopuspay ! "
                f"application/x-rtp,media=audio,encoding-name=OPUS,payload=96 ! whipsink whip-endpoint={url} auth-token={key}"
            )

        def flowing():
            before = packets()
            retry(lambda _: packets() >= before + 50, timeout=timedelta(seconds=45))

        start()
        wait_registered(alpha, "publisher")
        first, second = [f"http://[{address(machine)}]:8080/whip" for machine in workers]
        for url in [first, second]:
            alpha.wait_until_succeeds(publisher_ns + f"curl -gfsS -X OPTIONS {url}", timeout=30)
        initial = beta.succeed(invocation).strip()
        for room, transcode in [("passthrough", False), ("transcoded", True)]:
            with subtest(f"{room} WHIP audio reaches the listener"):
                watch(room)
                endpoint = rpc("CreateIngress", {
                    "input_type": "WHIP_INPUT", "name": room, "room_name": room,
                    "participant_identity": "speaker", "enable_transcoding": transcode,
                })
                key = endpoint["stream_key"]
                ingress_id = endpoint["ingress_id"]
                publish(room, first, key)
                subscribed(room, "speaker", "audio")
                if transcode:
                    beta.succeed("systemctl --no-block restart ingest")
                    beta.wait_until_succeeds(
                        f"journalctl -u ingest _SYSTEMD_INVOCATION_ID={initial} --grep 'finishing all ingress'", timeout=45
                    )
                    beta.wait_until_succeeds(
                        ingest_ns + "curl -gsS -o /dev/null -w '%{http_code}' http://[::1]:8080/availability | grep -x 503",
                        timeout=15,
                    )
                flowing()
                assert beta.succeed(invocation).strip() == initial

            with subtest(f"the other replica closes the {room} session"):
                active = state(ingress_id)
                assert active["status"] == "ENDPOINT_PUBLISHING", active
                resource = active["resource_id"]
                alpha.succeed(publisher_ns + f"curl -gfsS -X DELETE {second}/{key}/{resource}")
                alpha.wait_until_succeeds(f"journalctl -u listen-{room} --grep 'track unsubscribed.*speaker'", timeout=30)
                retry(lambda _: int(state(ingress_id)["ended_at"]) > 0, timeout=timedelta(seconds=30))
                ended = state(ingress_id)
                # The SDK can receive the SFU's acknowledgement of its own
                # Disconnect before the transcoder finishes reading errors.
                if transcode and ended["status"] == "ENDPOINT_ERROR":
                    assert ended["error"] == "room disconnected", ended
                    beta.succeed(f"journalctl -u ingest --grep 'server initiated leave.*{resource}.*CLIENT_INITIATED'")
                else:
                    assert ended["status"] == "ENDPOINT_INACTIVE", ended
                alpha.succeed(f"systemctl stop publish-{room}")
                if transcode:
                    publish("reuse", second, key)
                    retry(lambda _: state(ingress_id)["status"] == "ENDPOINT_PUBLISHING", timeout=timedelta(seconds=30))
                    assert state(ingress_id)["resource_id"] != resource
                    flowing()
                    alpha.succeed("systemctl stop publish-reuse")
                alpha.succeed(f"systemctl stop listen-{room}")
                check_logs(key)
        beta.wait_until_succeeds(f"systemctl is-active ingest && test $({invocation}) != {initial}", timeout=45)
      '';
    });
  };
}
