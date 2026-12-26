import json
import shlex
from uuid import uuid4


class Matrix:
    def __init__(self, machine, namespace, base_url="http://[::1]:8008"):
        self.machine = machine
        self.namespace = namespace
        self.base_url = base_url

    def request(self, method, path, body=None, token=None, status=200):
        command = [
            "curl", "--silent", "--show-error", "--noproxy", "*", "--max-time", "30",
            "--globoff", "--request", method, "--write-out", "\\n%{http_code}",
        ]
        if body is not None:
            command.extend(["--json", json.dumps(body)])
        if token:
            command.extend(["--header", f"Authorization: Bearer {token}"])
        command.append(self.base_url + path)
        # The test driver's succeed() logs the command, including bearer tokens.
        result, output = self.machine.execute(inside(shlex.join(command), self.namespace))
        assert result == 0, (method, path, result, output)
        response, code = output.rstrip().rsplit("\n", 1)
        assert int(code) == status, (method, path, code, response)
        return json.loads(response)

    def register(self, username, password, registration_token):
        path = "/_matrix/client/v3/register"
        body = {"username": username, "password": password}
        session = self.request("POST", path, body, status=401)["session"]
        body["auth"] = {
            "type": "m.login.registration_token",
            "token": registration_token,
            "session": session,
        }
        return self.request("POST", path, body)["access_token"]

    def login(self, username, password):
        return self.request("POST", "/_matrix/client/v3/login", {
            "type": "m.login.password",
            "identifier": {"type": "m.id.user", "user": username},
            "password": password,
        })["access_token"]

    def send(self, token, room_id, body):
        path = f"/_matrix/client/v3/rooms/{room_id}/send/m.room.message/{uuid4()}"
        content = {"msgtype": "m.text", "body": body}
        return self.request("PUT", path, content, token)["event_id"]
