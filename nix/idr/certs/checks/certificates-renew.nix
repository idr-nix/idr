top: {lib, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: {
    checks.certificates-renew = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./fixtures/certificates-project.nix {
          inherit top;
          project = config.checks.mk-project;
          useVM = !pkgs.stdenv.hostPlatform.isLinux;
        })
      ];
      name = "certificates-renew";
      testScript = ''
        ${builtins.readFile ./fixtures/certificates-setup.py}

        with subtest("issue a certificate with a custom persistent Lego directory"):
            prepare_certificates("${./fixtures/certificates-role.nix}")
            # It fails until its webroot exists. Declared here, since a later
            # change would evaluate the development shell again.
            blocked = 'tls-blocked = certificate "fourth.example.test" ./certs.enc.yaml {legoFlags = ["--http" "--http.webroot" "/var/lib/acme-blocked"];};'
            operator("sed -i " + shlex.quote("/idr.secrets = {/a " + blocked) + " nix/role/tls/flake-module.nix")
            update = 'direnv exec . env LEGO_PATH="$PWD/.data/custom-acme" idr-update-certs tls-first'
            other = 'direnv exec . env LEGO_PATH="$PWD/.data/other-acme" idr-update-certs tls-second'
            binding = "LEGO_EAB=true LEGO_EAB_KID=unknown LEGO_EAB_HMAC=" + "c3ludGhldGlj" * 4
            # The first run on each account fails: before it registers the
            # account's key, and because the server refuses to register it.
            for directory, failing, reason, working in [
                ("custom-acme", update.replace("tls-first", "tls-blocked"), "webroot path does not exist", update),
                ("other-acme", other.replace("LEGO_PATH", binding + " LEGO_PATH"), "acme:error:unauthorized", other),
            ]:
                output = machine.fail("su - operator -c " + shlex.quote("cd project && " + failing + " 2>&1"), timeout=900)
                assert reason in output, output
                operator(f"find .data/{directory} -path '*/accounts/*' -name '*.key' -exec sha256sum {{}} + > /tmp/account-key.sha256")
                operator(working)
                operator("sha256sum --check /tmp/account-key.sha256")
            operator("test ! -e .data/lego")
            operator("bash -o pipefail -c " + shlex.quote("find .data/custom-acme -path '*/accounts/*' -type f -exec sha256sum {} + | sort > /tmp/account-before.sha256"))
            original = decrypt("nix/role/tls/certs.enc.yaml")

        def set_issue_age(days):
            # Backdate only synthetic certificate metadata, leaving the system clock alone.
            timestamp = operator("date -u -d '" + str(days) + " days ago' --iso-8601=seconds").strip()
            operator(
                "direnv exec . sops set nix/role/tls/certs.enc.yaml "
                + shlex.quote('["tls-first_issue_date_unencrypted"]') + " "
                + shlex.quote(json.dumps(timestamp))
            )

        first_key = saved_public_key("nix/role/tls/certs.enc.yaml", "tls-first_cert_key")

        def lab_values(path):
            return json.loads(operator(
                "SOPS_AGE_KEY_FILE=${top.idr-lib.lab.files.age} sops decrypt --output-type json " + shlex.quote(path)
            ))

        with subtest("leave certificates younger than the days to renew untouched"):
            set_issue_age(29)
            operator("sha256sum nix/role/tls/certs.enc.yaml > /tmp/recent-cert.sha256")
            operator(update)
            operator("sha256sum --check /tmp/recent-cert.sha256")

        with subtest("replace thirty-day-old certificates and reuse their ACME account"):
            lab_recent = lab_values("nix/role/tls/certs.lab.yaml")
            set_issue_age(30)
            operator(update)
            renewed = decrypt("nix/role/tls/certs.enc.yaml")
            assert renewed["tls-first_cert"] != original["tls-first_cert"]
            assert saved_public_key("nix/role/tls/certs.enc.yaml", "tls-first_cert_key") == first_key
            assert renewed["application_token"] == original["application_token"]
            # The lab certificate is renewed with it, before its own date, and
            # keeps its key as well.
            lab_renewed = lab_values("nix/role/tls/certs.lab.yaml")
            assert lab_renewed["tls-first_cert"] != lab_recent["tls-first_cert"]
            assert lab_renewed["tls-first_cert_key"] == lab_recent["tls-first_cert_key"]
            assert lab_renewed["tls-second_cert"] == lab_recent["tls-second_cert"]
            # Read-only checks must not reload startup metadata after renewal.
            operator("sha256sum --check /tmp/account-before.sha256")
            assert operator("find .data/custom-acme -name account.json | wc -l").strip() == "1"
            operator("git diff --exit-code -- nix/role/tls/certs.enc.yaml")

        with subtest("a repeated scheduled update does not rewrite the renewed secrets"):
            operator("direnv exec . sha256sum nix/role/tls/certs.enc.yaml > /tmp/renewed-cert.sha256")
            operator(update)
            operator("sha256sum --check /tmp/renewed-cert.sha256")

        with subtest("a change of issuer replaces a recent certificate"):
            operator(update.replace("env LEGO_PATH", "env LEGO_SERVER=https://acme.test:14000/dir?new LEGO_PATH"))
            changed = decrypt("nix/role/tls/certs.enc.yaml")
            assert changed["tls-first_cert"] != renewed["tls-first_cert"]
            assert changed["tls-first_acme_server_unencrypted"].endswith("/dir?new")
            assert saved_public_key("nix/role/tls/certs.enc.yaml", "tls-first_cert_key") == first_key
            operator(update)
            renewed = decrypt("nix/role/tls/certs.enc.yaml")

        with subtest("save missing domains from the certificate without replacing it"):
            operator(
                "direnv exec . sops unset nix/role/tls/certs.enc.yaml "
                + shlex.quote('["tls-first_domains_unencrypted"]')
            )
            assert "tls-first_domains_unencrypted" not in decrypt("nix/role/tls/certs.enc.yaml")
            operator(update)
            saved = decrypt("nix/role/tls/certs.enc.yaml")
            assert saved["tls-first_cert"] == renewed["tls-first_cert"]
            assert saved["tls-first_domains_unencrypted"] == ["first.example.test"]

        with subtest("replace certificates whose declared domains changed"):
            # Saved domains that differ from the declaration, as after editing it.
            operator(
                "direnv exec . sops set nix/role/tls/certs.enc.yaml "
                + shlex.quote('["tls-first_domains_unencrypted"][0]') + " "
                + shlex.quote(json.dumps("previous.example.test"))
            )
            operator(update)
            changed = decrypt("nix/role/tls/certs.enc.yaml")
            assert changed["tls-first_cert"] != renewed["tls-first_cert"]
            assert changed["tls-first_domains_unencrypted"] == ["first.example.test"]

        authority = "nix/role/tls/authority.enc.json"
        update_authority = "direnv exec . idr-update-certs tls-authority"

        def authority_age(days):
            timestamp = operator("date -u -d '" + str(days) + " days ago' --iso-8601=seconds").strip()
            operator(
                "direnv exec . sops set " + authority + " "
                + shlex.quote('["tls-authority_issue_date_unencrypted"]') + " "
                + shlex.quote(json.dumps(timestamp))
            )

        def authority_text(certificate):
            machine.succeed("printf %s " + shlex.quote(certificate) + " > /tmp/authority.pem")
            return machine.succeed("openssl x509 -noout -enddate -ext basicConstraints,nameConstraints -in /tmp/authority.pem")

        with subtest("make a certificate authority that never expires, without an ACME account"):
            operator(update_authority)
            # Its certificate is readable without decrypting, its key is not.
            made = json.loads(operator("cat " + authority))
            assert made["tls-authority_ca_key"].startswith("ENC["), "the authority's key is not encrypted"
            assert made["tls-authority_next_ca_key"].startswith("ENC[")
            future_key = saved_public_key(authority, "tls-authority_next_ca_key")
            text = authority_text(made["tls-authority_ca_cert_unencrypted"])
            assert "notAfter=Dec 31 23:59:59 9999 GMT" in text and "CA:TRUE" in text, text
            assert "DNS:internal.example.test" in text and "IP:192.0.2.1/255.255.255.255" in text, text
            # A certificate that it signs, for a name that it may sign for and
            # for one that it may not.
            operator(
                "bash -euo pipefail -c "
                + shlex.quote(
                    'SOPS_AGE_KEY_FILE="$HOME/.config/idr/operator.age" sops decrypt --extract '
                    + """'["tls-authority_ca_key"]' """ + authority + " > /tmp/authority.key"
                )
            )
            for name in ["internal.example.test", "other.example.test"]:
                machine.succeed(
                    "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -days 1"
                    " -CA /tmp/authority.pem -CAkey /tmp/authority.key"
                    f" -subj /CN={name} -addext subjectAltName=DNS:{name}"
                    f" -addext basicConstraints=critical,CA:FALSE -keyout /dev/null -out /tmp/{name}.pem"
                )
            machine.succeed("openssl verify -CAfile /tmp/authority.pem /tmp/internal.example.test.pem")
            machine.fail("openssl verify -CAfile /tmp/authority.pem /tmp/other.example.test.pem")
            machine.succeed("rm /tmp/authority.key")

        with subtest("replace a certificate authority after its own days to renew"):
            authority_age(89)
            operator("direnv exec . sha256sum " + authority + " > /tmp/authority.sha256")
            operator(update_authority)
            operator("sha256sum --check /tmp/authority.sha256")
            lab_made = json.loads(operator("cat nix/role/tls/authority.lab.json"))
            authority_age(90)
            operator(update_authority)
            replaced = json.loads(operator("cat " + authority))
            assert replaced["tls-authority_ca_cert_unencrypted"] != made["tls-authority_ca_cert_unencrypted"]
            assert replaced["tls-authority_ca_cert_unencrypted"] == made["tls-authority_next_ca_cert_unencrypted"]
            # The lab authority gives way to its own prepared one with it.
            lab_replaced = json.loads(operator("cat nix/role/tls/authority.lab.json"))
            assert lab_replaced["tls-authority_ca_cert_unencrypted"] == lab_made["tls-authority_next_ca_cert_unencrypted"]
            assert lab_replaced["tls-authority_next_ca_cert_unencrypted"] != lab_made["tls-authority_next_ca_cert_unencrypted"]
            assert saved_public_key(authority, "tls-authority_ca_key") == future_key
            assert saved_public_key(authority, "tls-authority_next_ca_key") != future_key
            operator("direnv exec . sha256sum " + authority + " > /tmp/authority.sha256")
            operator(update_authority)
            operator("sha256sum --check /tmp/authority.sha256")

        with subtest("forced replacement discards the active and prepared signing keys"):
            operator("direnv exec . idr-update-certs --force " + authority + "#tls-authority")
            forced = json.loads(operator("cat " + authority))
            assert forced["tls-authority_force_unencrypted"]
            for field in ["tls-authority_ca_cert_unencrypted", "tls-authority_next_ca_cert_unencrypted"]:
                assert forced[field] not in replaced.values()
      '';
    };
  };
}
