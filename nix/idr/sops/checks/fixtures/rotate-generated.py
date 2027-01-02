"""Run all rotations in one operator shell so its startup hooks cannot repair the results."""

import base64
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile

file = Path("nix/machine/test-machine/config/generated.enc.json")
lab_file = Path("nix/machine/test-machine/config/generated.lab.json")
calls = Path(".data/vendor-calls")
token = secrets.token_hex(24)


def rotate(*options, fail=False, **environment):
    result = subprocess.run(
        ["idr-rotate-keys", "--generated", *options],
        env={**os.environ, **environment},
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    assert token not in result.stdout
    assert bool(result.returncode) == fail, result.stdout


def check_access(document):
    envelope = document["signer_access_unencrypted"]["declarations"]["111111111111"]
    payload = json.loads(envelope["payload"])
    assert payload["generation"] == 1
    assert payload["grant"]["user"] == "mesh-test"
    assert payload["grant"]["machine"] == "111111111111"
    with tempfile.TemporaryDirectory() as tmp:
        allowed, signature = Path(tmp) / "allowed", Path(tmp) / "signature"
        allowed.write_text("operator " + document["signer_pub_unencrypted"] + "\n")
        signature.write_text(envelope["signature"])
        subprocess.run(
            ["ssh-keygen", "-q", "-Y", "verify", "-f", allowed, "-I", "operator",
             "-n", "idr-mesh-access-v1", "-s", signature],
            input=envelope["payload"].encode(), check=True,
        )


def state():
    values = json.loads(subprocess.check_output(["sops", "decrypt", file]))
    encrypted = json.loads(file.read_bytes())
    for suffix in ("", "_next"):
        name = "signer" + suffix
        public = subprocess.check_output(
            ["ssh-keygen", "-y", "-P", "", "-f", "/dev/stdin"], input=values[name].encode()
        ).decode()
        assert public.split()[:2] == encrypted[name + "_pub_unencrypted"].split()[:2]
        cache = "cache" + suffix
        public = subprocess.check_output(
            ["nix", "key", "convert-secret-to-public"], input=values[cache].encode()
        ).decode().strip()
        assert public.startswith("test-cache-") and encrypted[cache].startswith("ENC[")
        assert public == encrypted[cache + "_pub_unencrypted"]
        assert public in encrypted["cache_trust_unencrypted"]
        assert len(values["password" + suffix]) == 64
        for key in (name, "password" + suffix):
            assert encrypted[key].startswith("ENC[")
    assert encrypted["password_previous"].startswith("ENC[")
    assert "signer_previous" not in encrypted
    public = subprocess.check_output(["wg", "pubkey"], input=values["tunnel"].encode())
    assert public.decode().strip() == encrypted["tunnel_pub_unencrypted"]
    assert len(base64.b64decode(values["shared"], validate=True)) == 32
    assert "shared_pub_unencrypted" not in encrypted
    assert len(bytes.fromhex(values["installation"])) == 32
    return values


def requests():
    return [line.split() for line in calls.read_text().splitlines()]


def lab():
    return json.loads(subprocess.check_output(["sops", "decrypt", lab_file]))


generated = state()
check_access(generated)
assert "token" not in generated
assert generated["password_previous"] == generated["password"]
assert generated["password_previous_at_unencrypted"] == 0
assert generated["password_generation_unencrypted"]["generation"] == 0
assert generated["password_generation_unencrypted"]["loginBase"] == 0
assert generated["signer_previous_pub_unencrypted"] == generated["signer_pub_unencrypted"]
assert len(generated["cache_trust_unencrypted"]) == 2
# A suffix alone does not give the tunnel generator ownership of a manual key.
subprocess.run(["sops", "set", file, '["tunnel_next"]', '"manual"'], check=True)
subprocess.run(["idr-rotate-keys", "--only", f"{file}#tunnel", "--force"], check=True)
initial = state()
assert initial["tunnel"] != generated["tunnel"]
assert initial["shared"] == generated["shared"]
assert initial["tunnel_next"] == "manual"
assert not calls.exists()
untouched = file.read_bytes()
rotate(fail=True)
assert file.read_bytes() == untouched
calls.unlink()

rotate(VENDOR_API_TOKEN=token)
before = state()
current, reserved = requests()
assert current[0] == "current" and reserved[0] == "next" and current[1] != reserved[1]
assert before["token"] == token + "-" + current[1]
assert before["token_next"] == token + "-" + reserved[1]
assert before["token_pub_unencrypted"] == "key-" + current[1]
assert before["token_next_pub_unencrypted"] == "key-" + reserved[1]
untouched = file.read_bytes()
assert token.encode() not in untouched
rotate()
assert file.read_bytes() == untouched
assert requests() == [current, reserved]

for field in ("signer", "password", "token", "cache"):
    subprocess.run(
        ["sops", "set", file, json.dumps([field + "@_unencrypted"]), json.dumps("interval=90day modified_ts=0")],
        check=True,
    )
untouched = file.read_bytes()
lab_before = lab()
rotate(fail=True, VENDOR_API_TOKEN=token, DROP_REPLY="yes")
assert file.read_bytes() == untouched
assert lab() == lab_before
# Rotating a SOPS data key changes ciphertext while the provider request is pending.
subprocess.run(["sops", "rotate", "--in-place", file], check=True)
assert json.loads(untouched)["token"] != json.loads(file.read_bytes())["token"]
rotate(VENDOR_API_TOKEN=token)
after = state()
check_access(after)
attempt, retried = requests()[2:]
assert attempt == retried and retried[0] == "next"
assert after["token_next"] == token + "-" + retried[1]
for field in ("signer", "password", "token", "cache"):
    assert after[field] == before[field + "_next"] != before[field]
    assert after[field + "_next"] not in (before[field], before[field + "_next"])

assert after["password_previous"] == before["password"]
assert after["password_previous_at_unencrypted"] > 0
assert after["password_generation_unencrypted"]["generation"] == 1
assert after["signer_previous_pub_unencrypted"] == before["signer_pub_unencrypted"]
assert after["token_pub_unencrypted"] == before["token_next_pub_unencrypted"]
assert after["cache_pub_unencrypted"] == before["cache_next_pub_unencrypted"]
assert len(after["cache_trust_unencrypted"]) == 3
assert before["cache_pub_unencrypted"] in after["cache_trust_unencrypted"]

# The lab values of what was rotated are promoted in the same way, before
# their own dates. No script runs for a lab value.
lab_after = lab()
for field in ("signer", "password", "cache"):
    assert lab_after[field] == lab_before[field + "_next"] != lab_before[field]
    assert lab_after[field + "_next"] not in (lab_before[field], lab_before[field + "_next"])
assert lab_after["password_previous"] == lab_before["password"]
assert lab_after["password_generation_unencrypted"]["generation"] == lab_before["password_generation_unencrypted"]["generation"] + 1
for field in ("tunnel", "shared", "installation"):
    assert lab_after[field] == lab_before[field]
assert not any(name.startswith("token") for name in lab_after)
assert token.encode() not in lab_file.read_bytes()

rotate("--force", VENDOR_API_TOKEN=token)
forced = state()
check_access(forced)
assert [slot for slot, _ in requests()[4:]] == ["current", "next"]
encrypted = json.loads(file.read_bytes())
for field in ("signer", "password", "token", "cache"):
    assert len({after[field], after[field + "_next"], forced[field], forced[field + "_next"]}) == 4
    assert encrypted[field + "_force_unencrypted"]
assert forced["password_previous"] == forced["password"]
assert forced["password_previous_at_unencrypted"] == 0
assert forced["password_generation_unencrypted"]["generation"] == 2
assert forced["signer_previous_pub_unencrypted"] == forced["signer_pub_unencrypted"]
assert not set(after["cache_trust_unencrypted"]).intersection(forced["cache_trust_unencrypted"])
assert generated["installation"] == after["installation"] == forced["installation"]
for field in ("tunnel", "shared"):
    assert initial[field] == after[field] != forced[field]
lab_forced = lab()
for field in ("signer", "password", "cache", "tunnel", "shared"):
    assert lab_forced[field] not in (lab_after[field], lab_after.get(field + "_next"))
assert lab_forced["installation"] == lab_after["installation"]

# Re-evaluate the tracked checkout, as a consumer of the prepared public key would.
refs = json.loads(subprocess.check_output([
    "nix", "eval", "--json", ".#nixosConfigurations.test-machine.config",
    "--apply", """c: with c.idr.secrets; [
      verify.source.template verifyNext.source.template
      c.sops.secrets.imported-next.key c.sops.secrets.nextToken.key
      cache.publicKeys firstClient.publicKey loginName.source.template
    ]""",
]))
assert refs[0].strip() == forced["signer_pub_unencrypted"].strip()
assert refs[1].strip() == forced["signer_next_pub_unencrypted"].strip()
assert refs[2:4] == ["password_next", "token_next"]
assert refs[4:] == [forced["cache_trust_unencrypted"], forced["token_pub_unencrypted"], "service-c"]
