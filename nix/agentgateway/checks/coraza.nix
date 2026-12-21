{
  top,
  lib,
  pkgs,
}: {meshFixture, ...}: let
  gatewayId = "666666666666";
  originId = "aaaaaaaaaaaa";
  python = pkgs.python3.withPackages (packages: [packages.aiohttp packages.h11]);
  # The server logs requests, echoes POST bodies, and serves an event stream.
  # A second request acknowledges the first event while the stream is open.
  origin = pkgs.writeText "coraza-test-origin.py" ''
    import asyncio
    from aiohttp import WSMsgType, web
    import h11

    acknowledged = asyncio.Event()

    async def handle(request):
        print(f"origin received {request.method} {request.path}", flush=True)
        if request.method == "POST":
            body = await request.read()
            if "/size/" in request.path:
                return web.Response(text=str(len(body)))
            return web.Response(body=body, content_type="text/plain")
        if request.path == "/stream":
            events = web.StreamResponse(headers={"content-type": "text/event-stream"})
            await events.prepare(request)
            await events.write(b"data: first\n\n")
            try:
                await asyncio.wait_for(acknowledged.wait(), timeout=12)
            except TimeoutError:
                return events
            await events.write(b"data: acknowledged\n\n")
            return events
        if request.path == "/ack":
            acknowledged.set()
        if request.path.endswith("/ws"):
            ws = web.WebSocketResponse()
            if request.query.get("reply") == "deny":
                ws.headers["X-Origin-Handshake"] = "deny"
            await ws.prepare(request)
            async for message in ws:
                if message.type == WSMsgType.TEXT:
                    await ws.send_str(message.data)
            return ws
        if request.path == "/observed/large-reply":
            return web.Response(body=b"inspect-prefix" + b"x" * (9 << 20) + b"tail", content_type="text/plain")
        if request.path.endswith("/response"):
            return web.Response(text="route-response-marker")
        return web.Response(text="ok")

    # aiohttp exposes initial request headers. This listener also reads the
    # trailing fields from the final HTTP/1.1 message event.
    async def report_trailer(reader, writer):
        conn = h11.Connection(h11.SERVER)
        body = bytearray()
        try:
            while True:
                event = conn.next_event()
                if event is h11.NEED_DATA:
                    conn.receive_data(await reader.read(8192))
                elif isinstance(event, h11.Data):
                    body.extend(event.data)
                elif isinstance(event, h11.EndOfMessage):
                    trailer = dict(event.headers).get(b"x-test-tail", b"missing")
                    reply = bytes(body) + b"/" + trailer
                    writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(reply) + reply)
                    await writer.drain()
                    break
                elif isinstance(event, h11.ConnectionClosed):
                    break
        finally:
            writer.close()

    async def listen_for_trailers(app):
        async with await asyncio.start_server(report_trailer, "::", 8081):
            yield

    app = web.Application(client_max_size=10 << 20)
    app.cleanup_ctx.append(listen_for_trailers)
    app.router.add_route("*", "/{tail:.*}", handle)
    web.run_app(app, host="::", port=8080)
  '';
  trailerClient = pkgs.writeText "coraza-test-request-trailer.py" ''
    import http.client
    import socket

    host = "${gatewayId}.mesh"
    with socket.create_connection((host, 80), timeout=10) as sock:
        sock.sendall(
            f"POST /trailers HTTP/1.1\r\nHost: {host}\r\n".encode()
            + b"Transfer-Encoding: chunked\r\nTrailer: X-Test-Tail\r\nConnection: close\r\n\r\n"
            + b"5\r\nfirst\r\n6\r\nsecond\r\n0\r\nX-Test-Tail: received\r\n\r\n"
        )
        response = http.client.HTTPResponse(sock)
        response.begin()
        assert response.status == 200, response.status
        body = response.read()
        assert body == b"firstsecond/received", body
  '';
  streamClient = pkgs.writeText "coraza-test-stream.py" ''
    import asyncio
    import aiohttp

    base = "http://${gatewayId}.mesh"

    async def check():
        async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=30)) as client:
            async with client.get(base + "/stream") as events:
                assert await events.content.readline() == b"data: first\n"
                async with client.get(base + "/ack") as ack:
                    assert await ack.read() == b"ok"
                assert await events.read() == b"\ndata: acknowledged\n\n"
            for path in ["/ws", "/protected/ws"]:
                async with client.ws_connect(base + path) as ws:
                    await ws.send_str("echo after the upgrade")
                    assert await ws.receive_str(timeout=5) == "echo after the upgrade"
            for path, headers in [("/ws", {"X-Caller": "first"}), ("/protected/ws?reply=deny", {})]:
                try:
                    async with client.ws_connect(base + path, headers=headers):
                        raise AssertionError(f"unexpected WebSocket upgrade on {path}")
                except aiohttp.WSServerHandshakeError as error:
                    assert error.status == 403, error
            async with client.get(base + "/observed/large-reply") as response:
                assert response.status == 200
                assert await response.read() == b"inspect-prefix" + b"x" * (9 << 20) + b"tail"

    asyncio.run(check())
  '';
  policy = mode: directives: {
    inherit mode;
    crs = false;
    requestBody = false;
    responseBody = false;
    afterCRS = directives;
  };
  # Each client chooses its own caller policy. All three reach the same routes.
  client = id: settings: {
    imports = [top.self.modules.service.agentgateway];
    idr.mesh.id = id;
    idr.agentgateway =
      {
        id = gatewayId;
        psk.exec = "printf %s ${meshFixture.psk}";
      }
      // settings;
    process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
    systemd.service = {
      wantedBy = lib.mkOverride 900 [];
      serviceConfig.DynamicUser = true;
    };
  };
  route = name: prefix: port: {
    inherit name;
    matches = [{path.pathPrefix = prefix;}];
    backends = [{host = "${originId}.mesh:${toString port}";}];
  };
in {
  imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
  name = "agentgateway-coraza";

  nodes.alpha.system.services = {
    first = client "777777777777" {
      coraza =
        (policy "block" [
          ''SecRule REQUEST_HEADERS:X-Caller "@streq first" "id:11001,phase:1,deny,status:403,log"''
          ''SecRule ARGS_POST:tag "@streq first-body" "id:11002,phase:2,deny,status:403,log"''
        ])
        // {requestBody = true;};
      corazaRoutes.llm = policy "block" [
        ''SecRule REQUEST_HEADERS:X-Caller "@streq replacement" "id:11009,phase:1,deny,status:403,log"''
      ];
      corazaRoutes.crs = null;
      corazaEndpoints.llm = null;
    };
    second = client "888888888888" {
      coraza = policy "block" [
        ''SecRule REQUEST_HEADERS:X-Caller "@streq second" "id:11003,phase:1,deny,status:403,log"''
      ];
      corazaRoutes.llm = null;
    };
    plain = client "999999999999" {
      corazaEndpoints.mcp = policy "block" [
        ''SecRule REQUEST_HEADERS:X-Caller "@streq tools" "id:11010,phase:1,deny,status:403,log"''
      ];
    };
    origin = {
      imports = [top.self.modules.service.mesh];
      idr.mesh = {
        id = originId;
        peers.${gatewayId} = {
          psk = meshFixture.secret "psk";
          inbound = {
            http = {
              proto = "tcp";
              port = 8080;
            };
            alternate = {
              proto = "tcp";
              port = 8081;
            };
          };
        };
      };
      process.argv = [(lib.getExe python) "${origin}"];
      systemd.service = {
        wantedBy = lib.mkOverride 900 [];
        serviceConfig.DynamicUser = true;
      };
    };
  };
  nodes.beta = {nodes, ...}: {
    system.services.gateway = {
      imports = map (name: nodes.alpha.system.services.${name}.idr.agentgateway.module) ["first" "second" "plain"];
      idr.mesh = {
        id = gatewayId;
        peers.${originId}.psk = meshFixture.secret "psk";
      };
      idr.agentgateway-server = {
        frontendPolicies.http.maxBufferSize = 8 * 1024 * 1024;
        gateways = {
          default.port = 80;
          llm.port = 8081;
          tools.port = 8082;
        };
        llm = {
          gateways = ["llm"];
          models = [
            {
              name = "example";
              provider = "openAI";
              params.baseUrl = "http://${originId}.mesh:8080/v1";
            }
          ];
        };
        mcp = {
          gateways = ["tools"];
          targets = [
            {
              name = "origin";
              openapi = {
                host = "${originId}.mesh:8080";
                schema = builtins.toJSON {
                  openapi = "3.0.0";
                  info = {
                    title = "Origin";
                    version = "1";
                  };
                  paths."/status".get = {
                    operationId = "status";
                    responses."200".description = "OK";
                  };
                };
              };
            }
          ];
        };
        routes = [
          (route "llm" "/caller-route" 8080)
          (route "protected" "/protected" 8080)
          (route "observed" "/observed" 8080)
          (route "crs" "/crs" 8080)
          (route "trailers" "/trailers" 8081)
          (route "plain" "/" 8080)
        ];
        # The gateway's own policy for every caller of the endpoint.
        coraza.endpoints.mcp = policy "block" [
          ''SecRule REQUEST_HEADERS:X-Gateway "@streq endpoint" "id:11020,phase:1,deny,status:403,log"''
        ];
        coraza.routes = {
          crs.mode = "block";
          protected =
            (policy "block" [
              ''SecRule REQUEST_HEADERS:X-Route "@streq marker" "id:11004,phase:1,deny,status:403,log"''
              ''SecRule RESPONSE_BODY "@contains route-response-marker" "id:11005,phase:4,deny,status:403,log"''
              ''SecRule RESPONSE_HEADERS:X-Origin-Handshake "@streq deny" "id:11007,phase:3,deny,status:403,log"''
            ])
            // {responseBody = true;};
          observed =
            (policy "detect" [
              ''SecRule REQUEST_HEADERS:X-Route "@streq marker" "id:11006,phase:1,deny,status:403,log"''
              ''SecRule RESPONSE_BODY "@beginsWith inspect-prefix" "id:11008,phase:4,pass,log"''
            ])
            // {
              requestBody = true;
              responseBody = true;
            };
        };
      };
      systemd.service.wantedBy = lib.mkOverride 900 [];
    };
  };

  testScript = ''
    ${meshFixture.script}

    from shlex import join

    def call(service, path, *args, port=80):
        command = join(["curl", "--noproxy", "*", "--silent", "--show-error", "--max-time", "10",
                        "--write-out", r"\n%{http_code}", *args, f"http://${gatewayId}.mesh:{port}{path}"])
        body, status = alpha.succeed(inside(command, service)).rsplit("\n", 1)
        return int(status), body

    setup_mesh()
    alpha.succeed("systemctl start --no-block first.service second.service plain.service origin.service")
    beta.succeed("systemctl start gateway.service")
    for service in ["first", "second", "plain", "origin"]:
        alpha.wait_for_unit(f"{service}.service", timeout=120)
        wait_registered(alpha, service)
    wait_registered(beta, "gateway")
    alpha.wait_until_succeeds(inside("curl --noproxy '*' -fsS --max-time 5 http://${gatewayId}.mesh/", "first") + " | grep -x ok", timeout=90)

    with subtest("each caller's policy follows its mesh identity across shared routes"):
        for service in ["first", "second", "plain"]:
            for marker in ["first", "second"]:
                expected = 403 if marker == service else 200
                for path in ["/", "/protected/check"]:
                    status, body = call(service, path, "--header", f"X-Caller: {marker}")
                    assert status == expected, (service, marker, path, status, body)
            assert call(service, "/protected/check", "--header", "X-Route: marker")[0] == 403
            assert call(service, "/", "--header", "X-Route: marker") == (200, "ok")
        # Caller-supplied headers cannot select another mesh identity or policy.
        headers = ["--header", "X-Forwarded-For: 127.0.0.1", "--header", "idr-coraza-policy: bogus",
                   "--header", "idr-coraza-source: ::1", "--header", "X-Caller: first"]
        assert call("first", "/", *headers)[0] == 403
        assert call("plain", "/", *headers) == (200, "ok")

    with subtest("caller policies apply to agentgateway's LLM and MCP routes"):
        model = call("plain", "/v1/models", port=8081)
        assert model[0] == 200 and '"example"' in model[1], model
        assert call("first", "/v1/models", "--header", "X-Caller: first", port=8081)[0] == 200
        assert call("second", "/v1/models", "--header", "X-Caller: second", port=8081)[0] == 403
        initialize = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-03-26", "clientInfo": {"name": "test", "version": "1"}, "capabilities": {}}})
        mcp = ["--header", "Content-Type: application/json", "--header", "Accept: application/json, text/event-stream", "--data", initialize]
        status, body = call("plain", "/mcp", *mcp, port=8082)
        assert status == 200 and '"serverInfo"' in body, (status, body)
        assert call("first", "/mcp", *mcp, "--header", "X-Caller: first", port=8082)[0] == 403
        assert call("plain", "/mcp", *mcp, "--header", "X-Caller: tools", port=8082)[0] == 403
        for caller in ["plain", "second"]:
            assert call(caller, "/mcp", *mcp, "--header", "X-Gateway: endpoint", port=8082)[0] == 403
        assert call("plain", "/", "--header", "X-Caller: tools") == (200, "ok")

    with subtest("two callers choose different policies for the same named HTTP route"):
        assert call("first", "/caller-route", "--header", "X-Caller: replacement")[0] == 403
        assert call("first", "/caller-route", "--header", "X-Caller: first") == (200, "ok")
        assert call("first", "/caller-route", "--data", "tag=first-body") == (200, "tag=first-body")
        for marker in ["replacement", "second"]:
            assert call("second", "/caller-route", "--header", f"X-Caller: {marker}") == (200, "ok")
        assert call("second", "/", "--header", "X-Caller: second")[0] == 403
        # Suppressing the caller policy leaves the gateway's own CRS in force.
        assert call("first", "/crs/document", "--header", "X-Caller: first") == (200, "ok")
        assert call("first", "/crs/document", "--request", "PROPFIND")[0] == 403

    with subtest("detection records a rule match and preserves the caller's blocking policy"):
        assert call("first", "/observed", "--header", "X-Route: marker") == (200, "ok")
        beta.wait_until_succeeds("journalctl -u gateway-coraza.service -b | grep -w 11006", timeout=10)
        assert call("first", "/observed", "--header", "X-Caller: first")[0] == 403

    with subtest("the bundled Core Rule Set permits ordinary requests and enforces its allowed methods"):
        assert call("plain", "/crs/document") == (200, "ok")
        document = '{"title":"weekly report"}'
        assert call("plain", "/crs/document", "--json", document) == (200, document)
        assert call("plain", "/document", "--request", "PROPFIND") == (200, "ok")
        assert call("plain", "/crs/document", "--request", "PROPFIND")[0] == 403
        beta.wait_until_succeeds("journalctl -u gateway-coraza.service -b | grep -w 911100", timeout=10)
        alpha.fail("journalctl -u origin.service -b | grep 'origin received PROPFIND /crs/document$'")

    with subtest("the gateway checks request bodies before the backend sees them"):
        assert call("first", "/denied-at-gateway", "--data", "tag=first-body")[0] == 403
        assert call("first", "/allowed", "--data", "tag=normal") == (200, "tag=normal")
        assert call("second", "/allowed", "--data", "tag=first-body") == (200, "tag=first-body")
        alpha.succeed("journalctl -u origin.service -b | grep 'origin received POST /allowed$'")
        alpha.fail("journalctl -u origin.service -b | grep 'origin received POST /denied-at-gateway$'")

    with subtest("uninspected, header-only and fully inspected requests retain their bodies and trailers"):
        for service in ["plain", "second", "first"]:
            alpha.succeed(inside("${lib.getExe pkgs.python3} ${trailerClient}", service))

    with subtest("the inspected request body may be exactly one MiB"):
        def size(service, amount, prefix="", chunked=False):
            transfer = "-H 'Transfer-Encoding: chunked' " if chunked else ""
            command = f"head -c {amount} /dev/zero | " + inside(
                "curl --noproxy '*' -sS --max-time 30 -w '|%{http_code}' -H 'Content-Type: application/octet-stream' "
                + transfer + f"--data-binary @- http://${gatewayId}.mesh{prefix}/size/{service}-{amount}", service)
            return alpha.succeed(command).strip().rsplit("|", 1)
        limit = 1 << 20
        assert size("first", limit) == [str(limit), "200"]
        assert size("first", limit + 1)[1] == "413"
        alpha.fail(f"journalctl -u origin.service -b | grep 'origin received POST /size/first-{limit + 1}$'")
        assert size("plain", limit + 1) == [str(limit + 1), "200"]
        # The gateway sends an 8 MiB prefix over gRPC; detection forwards
        # that prefix and the remaining bytes, also alongside blocking header rules.
        large = 9 << 20
        for service in ["plain", "second"]:
            assert size(service, large, "/observed", chunked=True) == [str(large), "200"]

    with subtest("the selected route inspects response bodies from every caller"):
        for service in ["first", "second", "plain"]:
            status, body = call(service, "/protected/response")
            assert status == 403 and "route-response-marker" not in body, (service, status, body)
            assert call(service, "/response") == (200, "route-response-marker")

    with subtest("event streams, upgraded connections and partially inspected responses deliver their payloads"):
        alpha.succeed(inside("${lib.getExe python} ${streamClient}", "first"))
        beta.wait_until_succeeds("journalctl -u gateway-coraza.service -b | grep -w 11008", timeout=10)

    with subtest("an unavailable processor closes protected routes and ordinary traffic can pass"):
        beta.succeed("systemctl stop gateway-coraza.service")
        # Count connection attempts to the stopped processor inside the gateway.
        # A skipped call should not open a socket, even on a route another caller protects.
        beta.succeed(inside("nft 'add table ip coraza_test; add counter ip coraza_test opens; "
                            "add chain ip coraza_test output { type filter hook output priority 0; }; "
                            "add rule ip coraza_test output ip daddr 127.0.0.1 tcp dport 1023 tcp flags & syn == syn counter name opens'", "gateway"))
        opens = inside("nft list counter ip coraza_test opens", "gateway")
        assert call("second", "/caller-route", "--header", "X-Caller: second") == (200, "ok")
        assert call("first", "/v1/models", port=8081)[0] == 200
        beta.succeed(opens + " | grep -w 'packets 0'")
        assert 500 <= call("first", "/caller-route")[0] < 600
        assert 500 <= call("first", "/crs/document")[0] < 600
        beta.wait_until_succeeds(opens + " | grep -E 'packets [1-9]'", timeout=10)
        beta.succeed(inside("nft delete table ip coraza_test", "gateway"))
        for service, path in [("first", "/"), ("plain", "/protected/check")]:
            status, _ = call(service, path)
            assert 500 <= status < 600, (service, path, status)
        assert call("plain", "/") == (200, "ok")
        assert call("plain", "/observed", "--header", "X-Route: marker") == (200, "ok")
        beta.succeed("systemctl start gateway-coraza.service")
        alpha.wait_until_succeeds(inside("curl --noproxy '*' -fsS --max-time 5 http://${gatewayId}.mesh/", "first") + " | grep -x ok", timeout=30)
        assert call("first", "/", "--header", "X-Caller: first")[0] == 403
  '';
}
