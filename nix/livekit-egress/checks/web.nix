top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    pageId = "777777777777";
    url = "http://${pageId}.mesh:8080/";
  in {
    checks.livekit-egress-web = pkgs.testers.runNixOSTest ({
      meshFixture,
      egress,
      nodes,
      ...
    }: let
      metrics = nodes.beta.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.recorder.metrics.livekit-egress.address;
    in {
      name = "livekit-egress-web";
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];

      nodes.alpha.system.services.page = meshFixture.mkService {
        id = pageId;
        peers = [egress.recorderId];
        body = ''
          <!doctype html>
          <title>Recording</title>
          <body style="background: red">
            <h1>LiveKit</h1>
            <script>
              setInterval(() => {
                const style = document.body.style;
                style.backgroundColor = style.backgroundColor === 'red' ? 'lime' : 'red';
              }, 500);
              const audio = new AudioContext();
              const tone = audio.createOscillator();
              tone.frequency.value = 880;
              tone.connect(audio.destination);
              tone.start();
              audio.resume().then(() => console.log('START_RECORDING'));
            </script>
        '';
      };
      nodes.beta = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        environment.systemPackages = [guest.iproute2];
        system.services.recorder = {
          idr.mesh.peers.${pageId}.psk = meshFixture.secret "psk";
          idr.dataDirs.default.path = "/srv/recordings";
          idr.livekit-egress.settings.storage.prefix = "/var/lib/livekit-egress-recorder/";
        };
      };

      testScript = ''
        ${meshFixture.script}
        ${egress.script}
        marker = "probe-credential-42"

        def check_journals():
            for machine, unit, events in [
                (alpha, "media", ["API Egress.StopEgress"]),
                (beta, "recorder", ["request received", "egress_complete"]),
            ]:
                machine.succeed("journalctl --sync")
                entries = machine.succeed(f"journalctl -b -u {unit} -o cat")
                for event in events:
                    assert event in entries, (unit, event)
                assert marker not in entries, unit

        start()
        alpha.succeed("systemctl start page.service")
        beta.wait_until_succeeds(inside("curl -fsS ${url}", "recorder"), timeout=60)

        with subtest("a sandboxed Chromium renderer captures the mesh page"):
            web_request = {
                "url": f"${url}?token={marker}",
                "await_start_signal": True,
                "advanced": {"width": 640, "height": 360, "framerate": 10},
                "file_outputs": [{"file_type": "MP4", "filepath": "page.mp4"}],
            }
            job = rpc("StartWebEgress", web_request)["egress_id"]
            wait_for_egress(job, "EGRESS_ACTIVE")
            renderer = beta.succeed("pgrep -of ' [-]-type=renderer( |$)'").strip()
            parent = beta.succeed("systemctl show -P MainPID recorder").strip()
            beta.succeed(
                f"grep -q recorder.service /proc/{renderer}/cgroup",
                f"test ! /proc/{renderer}/ns/pid -ef /proc/{parent}/ns/pid",
                f"grep -Eq '^Seccomp:[[:space:]]+2$' /proc/{renderer}/status",
                f"cat /proc/{renderer}/environ >/dev/null",
            )
            beta.fail(f"grep -aq -- --no-sandbox /proc/{renderer}/cmdline")
            beta.fail(f"grep -zq '^EGRESS_HANDLER_' /proc/{renderer}/environ")
            beta.sleep(4)
            rpc("StopEgress", {"egress_id": job})
            wait_for_egress(job)
            check_journals()
            beta.wait_until_succeeds(
                "ip netns exec telemetry-collector curl -gfsS http://${metrics}/metrics "
                + """| grep -E '^livekit_egress_handler_results_total.*result="completed".* 1$'""",
                timeout=30,
            )

        with subtest("the MP4 contains both page colours and the browser's tone"):
            path = "/srv/recordings/data/page.mp4"
            frames = beta.succeed(
                f"${guest.ffmpeg-headless}/bin/ffmpeg -nostdin -v error -i {path} "
                + "-vf 'fps=4,scale=1:1:flags=area,format=rgb24' -f rawvideo - | od -An -v -w3 -tu1"
            )
            colours = [tuple(map(int, row.split())) for row in frames.splitlines()]
            assert any(red > 200 and green < 50 for red, green, blue in colours), colours
            assert any(green > 200 and red < 50 for red, green, blue in colours), colours
            assert_tone(beta, path, 880)

        def failed_start(data, expected):
            status = alpha.succeed(
                media_ns + "curl -sS --max-time 60 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' "
                + """-H "Authorization: Bearer $(cat /tmp/egress-token)" """
                + f"-d {shlex.quote(json.dumps(data))} http://127.0.0.1:7880/twirp/livekit.Egress/StartWebEgress"
            )
            assert status.strip() == expected, status
            check_journals()

        with subtest("the URL credential stays private on validation and dispatch failures"):
            failed_start(dict(web_request, url=web_request["url"].replace("http:", "rtsp:")), "400")
            beta.succeed("systemctl stop recorder.service")
            failed_start(web_request, "503")
      '';
    });
  };
}
