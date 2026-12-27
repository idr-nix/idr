"""Exercise the packaged issuer and clients that have only their deployed files."""

import concurrent.futures
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import time


def run(*args):
    return subprocess.check_output(args, text=True)


def deploy(generation):
    directory = Path(generation)
    directory.mkdir()
    authority = json.loads(Path("root.enc.json").read_text())
    for field in ["root_ca_key", "root_next_ca_key"]:
        assert authority[field].startswith("ENC[")
    for field in ["ca_cert", "next_ca_cert", "trust"]:
        (directory / field).write_text(authority["root_" + field + "_unencrypted"])
    # Each verifier learns trust solely from the current checkout.
    for field in ["ca_cert", "next_ca_cert"]:
        assert (directory / field).read_bytes().strip() in (directory / "trust").read_bytes()
    for name in ["server", "client"]:
        leaves = json.loads(run("sops", "decrypt", name + ".enc.json"))
        for part in ["leaf", "cert", "cert_key"]:
            field = name + "_" + part
            (directory / field).write_text(leaves[field])
        assert leaves[name + "_leaf"].count("BEGIN CERTIFICATE") == 1
        assert leaves[name + "_cert"].startswith(leaves[name + "_leaf"])
        assert leaves[name + "_cert"].count("BEGIN CERTIFICATE") >= 2
    return directory


def connect(server, client):
    listener = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    listener.load_cert_chain(server / "server_cert", server / "server_cert_key")
    listener.load_verify_locations(server / "trust")
    listener.verify_mode = ssl.CERT_REQUIRED
    caller = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    caller.load_cert_chain(client / "client_cert", client / "client_cert_key")
    caller.load_verify_locations(client / "trust")

    def answer():
        with listener.wrap_socket(left, server_side=True) as stream:
            assert ("URI", "spiffe://example.test/reader") in stream.getpeercert()["subjectAltName"]
            stream.sendall(b"ok")

    with concurrent.futures.ThreadPoolExecutor(1) as pool:
        left, right = socket.socketpair()
        left.settimeout(10)
        right.settimeout(10)
        done = pool.submit(answer)
        with caller.wrap_socket(right, server_hostname="web.example.test") as stream:
            assert ("IP Address", "192.0.2.1") in stream.getpeercert()["subjectAltName"]
            assert stream.recv(2) == b"ok"
        done.result()


def verify(trust, generation, purpose="sslserver", name="server", days=0, reject=False):
    result = subprocess.run([
        "openssl", "verify", "-trusted", trust, "-untrusted", generation / (name + "_cert"),
        "-purpose", purpose, "-attime", str(int(time.time()) + days * 86400), generation / (name + "_leaf")
    ], capture_output=True, text=True)
    assert bool(result.returncode) == reject, result.stderr


def rotate(generation):
    run("sops", "set", "root.enc.json", '["root_issue_date_unencrypted"]', '"2001-01-01T00:00:00Z"')
    run(changed, "root")
    return deploy(generation)


initial, changed, renamed = sys.argv[1:]
with tempfile.TemporaryDirectory() as workspace:
    os.chdir(workspace)
    os.umask(0o077)
    os.environ["PRJ_ROOT"] = workspace
    run("git", "init", "-q")
    os.environ["SOPS_AGE_KEY_FILE"] = str(Path("age.key").resolve())
    run("age-keygen", "-o", "age.key")
    recipient = run("age-keygen", "-y", "age.key").strip()
    Path(".sops.yaml").write_text(f"creation_rules:\n  - path_regex: .*\n    age: {recipient}\n")
    run(initial, "--initialize")
    original = deploy("initial")
    connect(original, original)
    subject = run("openssl", "x509", "-noout", "-subject", "-nameopt", "RFC2253", "-in", original / "client_leaf")
    assert all(value in subject for value in ["CN=Reader", "O=Example", "O=Operations"]), subject
    verify(original / "trust", original, "sslclient", reject=True)
    verify(original / "trust", original, name="client", reject=True)

    unchanged = Path("client.enc.json").read_bytes()
    run(changed, "server")
    assert Path("client.enc.json").read_bytes() == unchanged
    old = deploy("old")
    assert (old / "client_leaf").read_bytes() == (original / "client_leaf").read_bytes()
    assert (old / "server_leaf").read_bytes() != (original / "server_leaf").read_bytes()
    run("openssl", "verify", "-trusted", old / "trust", "-untrusted", old / "server_cert",
        "-verify_hostname", "alias.example.test", old / "server_leaf")
    before = {p: p.read_bytes() for p in Path(".").glob("*.enc.json")}
    run(changed)
    assert all(p.read_bytes() == data for p, data in before.items())

    current = rotate("current")
    assert (old / "next_ca_cert").read_bytes() == (current / "ca_cert").read_bytes()
    assert (old / "client_leaf").read_bytes() != (current / "client_leaf").read_bytes()
    connect(current, old)
    connect(old, current)

    # Only the original root is known to this verifier. It must be able to
    # validate the presentation chain two promotions later without advance trust.
    later = rotate("later")
    verify(old / "ca_cert", later)
    verify(later / "trust", old, "sslclient", "client", days=6)
    verify(later / "trust", old, "sslclient", "client", days=8, reject=True)

    run(changed, "--force", "root")
    reset = deploy("reset")
    connect(reset, reset)
    for previous in [old, current, later]:
        verify(reset / "trust", previous, reject=True)
        verify(previous / "trust", reset, reject=True)
        for key in ["ca_cert", "next_ca_cert"]:
            assert (previous / key).read_bytes().strip() not in (reset / "trust").read_bytes()

    # A verifier matches the authority name as well as its key.
    run(renamed, "root")
    named = deploy("renamed")
    verify(reset / "ca_cert", named)
    verify(named / "ca_cert", named)
    connect(reset, named)
    connect(named, reset)

    issuing = Path("issuing.enc.json")
    issuer = json.loads(issuing.read_text())
    Path("pinned").write_text(issuer["issuing_ca_cert_unencrypted"])
    # The changed issuer renewed this certificate without rotating its key.
    run("sops", "set", issuing, '["issuing_key_date_unencrypted"]', '"2001-01-01T00:00:00Z"')
    run(renamed, "issuing")
    renewed = deploy("renewed")
    bridges = json.loads(issuing.read_text())["issuing_pki_unencrypted"]["bridges"]
    assert len(bridges) == 1
    Path("links").write_text("".join(b["certificate"] for b in bridges))
    run("openssl", "verify", "-partial_chain", "-trusted", "pinned", "-untrusted", "links", renewed / "server_leaf")
    verify(named / "ca_cert", renewed)
