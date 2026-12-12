# An S3 service for repository checks: Garage on the node, behind nginx
# with TLS as s3.example.test, and a bucket with keys and their grants.
{
  pkgs,
  lib,
}: rec {
  certificates = pkgs.runCommand "postgresql-s3-certificates" {nativeBuildInputs = [pkgs.openssl];} ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 36500 -subj /CN=test-ca -keyout $out/ca.key -out $out/ca.pem 2>/dev/null
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=s3.example.test -keyout $out/s3.key -out s3.csr 2>/dev/null
    printf 'subjectAltName=DNS:s3.example.test\n' > ext
    openssl x509 -req -in s3.csr -CA $out/ca.pem -CAkey $out/ca.key -CAcreateserial -days 36500 -extfile ext -out $out/s3.pem 2>/dev/null
  '';

  # A key's ID and secret, as Garage imports them.
  key = letters: {
    id = "GK00000000000000000000${letters}";
    secret = "${letters}${builtins.substring 4 60 "000000000000000000000000000000000000000000000000000000000000000000"}";
  };

  # Where a repository is, in pgBackRest's options.
  repository = path: {
    repo1-type = "s3";
    repo1-path = path;
    repo1-s3-bucket = "backups";
    repo1-s3-endpoint = "s3.example.test";
    repo1-s3-region = "garage";
    repo1-s3-uri-style = "path";
    repo1-storage-ca-file = "${certificates}/ca.pem";
  };

  node = {
    services.garage = {
      enable = true;
      package = pkgs.garage_2;
      settings = {
        replication_factor = 1;
        rpc_bind_addr = "[::1]:3901";
        rpc_public_addr = "[::1]:3901";
        rpc_secret = "5c1915fa04d0b6739675c61bf5907eb0fe3d9c69850c83820f51b4d25d13868c";
        s3_api = {
          s3_region = "garage";
          api_bind_addr = "[::1]:3900";
        };
      };
    };
    services.nginx = {
      enable = true;
      virtualHosts."s3.example.test" = {
        onlySSL = true;
        sslCertificate = "${certificates}/s3.pem";
        sslCertificateKey = "${certificates}/s3.key";
        locations."/" = {
          proxyPass = "http://[::1]:3900";
          extraConfig = ''
            proxy_set_header Host $host;
            client_max_body_size 0;
            proxy_request_buffering off;
          '';
        };
      };
    };
    networking.firewall.allowedTCPPorts = [443];
    virtualisation.diskSize = 4096;
  };

  # The bucket `backups`, and each key with its grants, as Garage's flags:
  # `{writer = {key = key "aaaa"; grants = ["--read" "--write"];};}`.
  setup = machine: keys:
    ''
      ${machine}.wait_for_unit("garage.service")
      ${machine}.wait_for_unit("nginx.service")
      node = ${machine}.wait_until_succeeds("garage node id", timeout=60).split("@")[0]
      ${machine}.wait_until_succeeds(f"garage layout assign -z dc1 -c 1G {node}", timeout=60)
      ${machine}.succeed("garage layout apply --version 1")
      ${machine}.succeed("garage bucket create backups")
    ''
    + lib.concatStrings (lib.mapAttrsToList (name: entry:
      "${machine}.succeed(\"garage key import --yes -n ${name} ${entry.key.id} ${entry.key.secret}\")\n"
      + lib.optionalString (entry.grants != []) "${machine}.succeed(\"garage bucket allow ${lib.concatStringsSep " " entry.grants} backups --key ${name}\")\n")
    keys);
}
