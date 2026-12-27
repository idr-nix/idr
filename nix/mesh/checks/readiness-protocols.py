"""Check generated protocol commands against local application listeners."""

import concurrent.futures
import contextlib
import http.server
import json
import socketserver
import subprocess
import sys
import threading
import time

import dns.message
import dns.rrset
import grpc
from grpc_health.v1 import health, health_pb2, health_pb2_grpc


class HTTP(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response({"/ready": 200, "/accepted": 202, "/redirect": 302}[self.path])
        if self.path == "/redirect":
            self.send_header("Location", "/ready")
        self.end_headers()

    def log_message(self, *args):
        pass


class DNS(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        query = dns.message.from_wire(data)
        response = dns.message.make_response(query)
        if query.question[0].name.to_text() == "voice.example.":
            response.answer.append(dns.rrset.from_text("voice.example.", 5, "IN", "AAAA", "2001:db8::1"))
        sock.sendto(response.to_wire(), self.client_address)


class Health(health.HealthServicer):
    def Check(self, request, context):
        if request.service == "slow":
            time.sleep(1.5)
        return super().Check(request, context)


def run(fixtures):
    for fixture in fixtures:
        with contextlib.ExitStack() as stack:
            port = fixture["port"]
            try:
                httpd = stack.enter_context(http.server.HTTPServer(("127.0.0.1", port), HTTP))
                dnsd = stack.enter_context(socketserver.UDPServer(("127.0.0.1", port), DNS))
                pool = stack.enter_context(concurrent.futures.ThreadPoolExecutor(max_workers=2))
                rpc = grpc.server(pool, options=(("grpc.so_reuseport", 0),))
                rpc.add_insecure_port(f"127.0.0.1:{port + 1}")
            except (OSError, RuntimeError):
                continue
            service = Health()
            service.set("voice", health_pb2.HealthCheckResponse.SERVING)
            service.set("slow", health_pb2.HealthCheckResponse.SERVING)
            health_pb2_grpc.add_HealthServicer_to_server(service, rpc)
            rpc.start()
            stack.callback(lambda: rpc.stop(0).wait())
            for server in (httpd, dnsd):
                threading.Thread(target=server.serve_forever, daemon=True).start()
                stack.callback(server.shutdown)

            with open(fixture["checks"]) as file:
                checks = json.load(file)["checks"]

            def check(name, expected):
                result = subprocess.run(checks[name]["exec"], capture_output=True, timeout=5)
                assert (result.returncode == 0) == expected, (name, result.returncode, result.stderr)

            for name in ["api", "accepted", "socket", "name", "rpc", "slow"]:
                check(name, True)
            for name in ["redirect", "missing"]:
                check(name, False)
            service.set("voice", health_pb2.HealthCheckResponse.NOT_SERVING)
            check("rpc", False)
            return
    raise RuntimeError("Could not bind the readiness test listeners")


with open(sys.argv[1]) as file:
    run(json.load(file))
