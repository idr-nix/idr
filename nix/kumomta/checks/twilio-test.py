
import base64
import shlex
from email.message import EmailMessage
from email.policy import SMTP

smtp = "swaks -6 --server eeeeeeeeeeee.mesh --port 25"
database = "/var/lib/private/kumomta-mail/twilio.sqlite"

def ready():
    for service in ["mail", "reports", "notices"]:
        beta.wait_for_unit(service + ".service")
        wait_registered(beta, service)
    for service in ["reports", "notices"]:
        beta.wait_until_succeeds(inside(smtp + " --quit-after EHLO", service), timeout=60)

def message(subject, client="reports"):
    m = EmailMessage(policy=SMTP)
    m["From"] = client + "@example.test"
    m["To"] = "team@example.test"
    m["Subject"] = subject
    m.set_content("Café <&> €")
    return m

def submit(m, client="reports", rcpt="team@example.test", reject=False):
    command = f"{smtp} --from {client}@example.test --to {rcpt} --data {shlex.quote(m.as_string())} 2>&1"
    status, out = beta.execute(inside(command, client))
    if reject:
        assert status != 0 and "554 " in out, out[-300:]
    else:
        assert status == 0, out[-300:]

def posts():
    return [json.loads(line) for line in alpha.succeed("cat /run/twilio/posts").splitlines()]

def wait_for_posts(n):
    alpha.wait_until_succeeds(f"test $(wc -l < /run/twilio/posts) -ge {n}", timeout=40)
    assert len(posts()) == n
    return posts()[-1]

def wait_status(ident, status):
    sql = shlex.quote(f"SELECT status FROM receipts WHERE id='{ident}'")
    beta.wait_until_succeeds(f"sqlite3 -readonly {database} {sql} | grep -Fx {status}", timeout=65)

start_all()
alpha.wait_for_unit("idr-etcd-rbac-main.service")
alpha.wait_for_unit("twilio.service")
ready()

with subtest("The original SMTP transaction must fit the provider"):
    m = message("amp")
    m.add_alternative("<p>body</p>", subtype="html")
    m.add_alternative("<html amp4email>extra</html>", subtype="x-amp-html")
    submit(m, reject=True)
    m = message("cc")
    m["Cc"] = "other@example.test"
    submit(m, reject=True)
    m = message("reply")
    m["Reply-To"] = "office@example.test"
    submit(m, reject=True)
    submit(message("blind"), rcpt="team@example.test,blind@example.test", reject=True)
    submit(message("{{unsupported}}"), reject=True)
    alpha.fail("test -s /run/twilio/posts")

with subtest("A refused connection can retry both alternatives, inline content and an attachment"):
    m = message("Rapport ✓")
    m.add_alternative('<img src="cid:logo">', subtype="html")
    m.get_payload()[1].add_related(b"\x89PNG\x00\xfe", maintype="image", subtype="png",
                                   cid="<logo>", filename="test.png", disposition="inline")
    m.add_attachment(b"%PDF\x00\xff\x80\x01", maintype="application", subtype="pdf", filename="résumé.pdf")
    alpha.succeed("systemctl stop twilio.service")
    submit(m)
    beta.wait_until_succeeds(inside(
        """curl -fsS 'http://[::1]:8000/metrics' | grep -E '^total_messages_transfail\\{service="lua"\\} [1-9]'""",
        "mail"), timeout=30)
    beta.wait_until_succeeds(f"""sqlite3 -readonly {database} 'SELECT status FROM receipts' | grep -Fx deferred""", timeout=10)
    alpha.succeed("systemctl start twilio.service")
    first = wait_for_posts(1)
    assert first["sid"] == "primary"
    # The alert for a stalled queue counts these deliveries by their route.
    beta.wait_until_succeeds(inside(
        """curl -fsS 'http://[::1]:8000/metrics' | grep -E '^total_messages_delivered_by_provider\\{[^}]*provider="[^"]*\\.idr-twilio\\.invalid"[^}]*\\} [1-9]'""",
        "mail"), timeout=30)
    content = first["msg"]["content"]
    assert content["subject"] == "Rapport ✓" and content["text"].strip() == "Café <&> €"
    assert 'src="cid:logo"' in content["html"]
    logo, pdf = content["attachments"]
    assert logo["cid"] == "logo" and base64.b64decode(logo["content"]) == b"\x89PNG\x00\xfe"
    assert pdf["filename"] == "résumé.pdf" and base64.b64decode(pdf["content"]) == b"%PDF\x00\xff\x80\x01"

with subtest("One account's retry window does not pause the other"):
    submit(message("pause"))
    prior = wait_for_posts(2)
    submit(message("notice", "notices"), "notices")
    notice = wait_for_posts(3)
    assert notice["sid"] == "secondary" and "&lt;&amp;&gt;" in notice["msg"]["content"]["html"]
    retry_post = wait_for_posts(4)
    assert retry_post["msg"] == prior["msg"] and retry_post["at"] - prior["at"] >= 5
    wait_status(first["msg"]["tags"]["kumo_id"], "DELIVERED")
    wait_status(notice["msg"]["tags"]["kumo_id"], "UNDELIVERED")
    beta.wait_until_succeeds("""grep -F 'status="UNDELIVERED"} 1' /run/kumomta-mail/twilio.prom""", timeout=30)

with subtest("Never replay a POST after losing its response"):
    submit(message("crash"))
    alpha.wait_until_succeeds("test -e /run/twilio/pending", timeout=15)
    ident = wait_for_posts(5)["msg"]["tags"]["kumo_id"]
    beta.succeed("systemctl kill --kill-whom=main --signal=SIGKILL mail.service")
    ready()
    alpha.wait_until_succeeds(f"grep -Fx 'kumo_id {ident} 1' /run/twilio/gets", timeout=20)
    assert len(posts()) == 5

with subtest("Permanent and uncertain failures remain distinguishable"):
    for n, subject, state in [(6, "invalid", "failed"), (7, "uncertain", "unknown")]:
        submit(message(subject))
        wait_status(wait_for_posts(n)["msg"]["tags"]["kumo_id"], state)
    beta.fail("journalctl -u mail -o cat | grep -E 'secret-primary|sensitive-provider-error'")

with subtest("A change of route affects only new mail, while a key rotation reaches pending mail"):
    alpha.succeed("touch /run/twilio/rotated")
    submit(message("held"))
    held = wait_for_posts(8)
    assert held["sid"] == "primary"
    beta.wait_until_succeeds(f"""sqlite3 -readonly {database} 'SELECT status FROM pauses' | grep -Fx 401""", timeout=10)
    beta.succeed("/run/booted-system/specialisation/rotate/bin/switch-to-configuration test", timeout=120)
    ready()
    submit(message("new route"))
    wait_for_posts(10)
    resent, fresh = sorted(posts()[8:], key=lambda r: r["msg"]["content"]["subject"])
    assert resent["sid"] == "rotated" and resent["msg"] == held["msg"]
    assert fresh["sid"] == "secondary" and fresh["msg"]["content"]["subject"] == "new route"
