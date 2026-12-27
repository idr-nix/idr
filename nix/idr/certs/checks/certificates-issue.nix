top: {lib, ...}: {
  perSystem = {
    config,
    pkgs,
    ...
  }: {
    checks.certificates-issue = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./fixtures/certificates-project.nix {
          inherit top;
          project = config.checks.mk-project;
          useVM = !pkgs.stdenv.hostPlatform.isLinux;
        })
      ];
      name = "certificates-issue";
      testScript = ''
        ${builtins.readFile ./fixtures/certificates-setup.py}

        with subtest("configure certificate issuance in a role with operator recipients"):
            prepare_certificates("${./fixtures/certificates-role.nix}")

        with subtest("issue a selected certificate and preserve unrelated encrypted values"):
            operator("direnv exec . idr-update-certs tls-first")
            operator("git diff --exit-code -- nix/role/tls/certs.enc.yaml")
            first = decrypt("nix/role/tls/certs.enc.yaml")
            assert first["application_token"] == "synthetic application value"
            assert "BEGIN CERTIFICATE" in first["tls-first_cert"]
            assert "tls-second_cert" not in first and "tls-fourth_cert" not in first
            assert "tls-third_cert" not in decrypt("nix/role/tls/certs.enc.json")
            assert operator("git show :nix/role/tls/certs.enc.yaml").strip() == operator("cat nix/role/tls/certs.enc.yaml").strip()
            operator("find .data/lego -path '*/accounts/*' -type f -exec sha256sum {} + | sort > /tmp/account-before.sha256")

        with subtest("issue all remaining certificates into shared YAML and separate JSON files"):
            operator("direnv exec . idr-update-certs")
            both = decrypt("nix/role/tls/certs.enc.yaml")
            assert both["application_token"] == first["application_token"]
            assert both["tls-first_cert"] == first["tls-first_cert"]
            assert "BEGIN CERTIFICATE" in both["tls-second_cert"]
            assert "BEGIN CERTIFICATE" in both["tls-fourth_cert"]
            assert both["tls-fourth_acme_server_unencrypted"].endswith("/dir?private")
            assert both["tls-fourth_cert"] != both["tls-second_cert"]
            assert "BEGIN CERTIFICATE" in decrypt("nix/role/tls/certs.enc.json")["tls-third_cert"]
            # Evaluation reads the domains without decrypting the file.
            assert json.loads(operator("cat nix/role/tls/certs.enc.json"))["tls-third_domains_unencrypted"] == ["third.example.test"]
            assert both["tls-second_domains_unencrypted"] == ["second.example.test"]
            operator("sha256sum --check /tmp/account-before.sha256")
            assert operator("find .data/lego -name account.json | wc -l").strip() == "2"
            assert not operator("find .data/lego -type f \\( -name '*.key' -o -name '*.pem' \\) -perm /077 -print")
            operator("git diff --exit-code -- nix/role/tls/certs.enc.yaml nix/role/tls/certs.enc.json")
            operator("git ls-files --error-unmatch nix/role/tls/certs.enc.yaml nix/role/tls/certs.enc.json")

        with subtest("certificates with the same first domain and server keep their own domains and keys"):
            public_keys = []
            for path, name, domains in [
                ("nix/role/tls/certs.enc.yaml", "tls-second", ["second.example.test"]),
                ("nix/role/tls/certs.enc.json", "tls-shared", ["second.example.test", "fourth.example.test"]),
            ]:
                machine.succeed("printf %s " + shlex.quote(decrypt(path)[name + "_cert"]) + " > /tmp/issued.pem")
                names = machine.succeed("openssl x509 -noout -ext subjectAltName -in /tmp/issued.pem").splitlines()[1]
                assert {entry.strip() for entry in names.split(",")} == {"DNS:" + domain for domain in domains}, names
                public_key = machine.succeed("openssl x509 -noout -pubkey -in /tmp/issued.pem")
                saved_key = operator(
                    "bash -euo pipefail -c "
                    + shlex.quote(
                        'SOPS_AGE_KEY_FILE="$HOME/.config/idr/operator.age" sops decrypt --extract '
                        + f"""'["{name}_cert_key"]' {path} | openssl pkey -pubout"""
                    )
                )
                assert saved_key == public_key, f"{name} was saved with another certificate's key"
                public_keys.append(public_key)
            assert public_keys[0] != public_keys[1]

        with subtest("forced rotation honors a pinned key in the same file"):
            file = "nix/role/tls/certs.enc.yaml"
            first_key = saved_public_key(file, "tls-first_cert_key")
            second_key = saved_public_key(file, "tls-second_cert_key")
            operator("direnv exec . idr-rotate-keys --only " + file + "#tls-second --force")
            operator("direnv exec . idr-update-certs --force tls-first")
            forced = decrypt(file)
            assert forced["tls-second_force_unencrypted"]
            assert saved_public_key(file, "tls-second_cert_key") != second_key
            assert "tls-first_force_unencrypted" not in forced
            assert saved_public_key(file, "tls-first_cert_key") == first_key

        with subtest("export synthetic issued certificates for the runtime TLS check"):
            machine.succeed("cp /home/operator/project/nix/role/tls/certs.enc.yaml /tmp/certs.enc.yaml")
            machine.succeed("cp /home/operator/.config/idr/operator.age /tmp/operator.age")
            operator('curl --fail --cacert "$IDR_TEST_ACME_CA" https://acme.test:15000/roots/0 > /tmp/certificate-ca.pem')
            # All identities and certificate keys in this output are disposable test data.
            machine.copy_from_machine("/tmp/certs.enc.yaml")
            machine.copy_from_machine("/tmp/operator.age")
            machine.copy_from_machine("/tmp/certificate-ca.pem")
      '';
    };
  };
}
