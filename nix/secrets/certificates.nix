# When the certificates among a machine's SOPS secrets expire, as metrics.
# They are recognized by their content, wherever they were issued.
{
  top,
  lib,
  pkgs,
  # The files of the secrets by name.
  files,
}: let
  directory = "idr-secrets-certificates";
  list = pkgs.writers.writeJSON "idr-secrets-certificates.json" files;
  measure =
    pkgs.writers.writeNu "idr-secrets-certificates" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.openssl pkgs.coreutils])];
    } ''
      def seconds [which: string, dates: string] {
        $dates | lines | where ($it | str starts-with $"($which)=") | first | str replace $"($which)=" "" | into datetime | format date "%s"
      }

      def main [list: path, output: path] {
        let measured = open $list | items {|name, file|
          # A chain begins with the certificate itself. Keys never leave OpenSSL.
          let read = ^openssl x509 -in $file -noout -startdate -enddate | complete
          if $read.exit_code == 0 { {name: $name, start: (seconds "notBefore" $read.stdout), end: (seconds "notAfter" $read.stdout)} }
        } | compact
        [
          "# HELP idr_secret_certificate_start_seconds Since when the certificate in a secret is valid, in seconds since the epoch."
          "# TYPE idr_secret_certificate_start_seconds gauge"
          ...($measured | each {|it| $"idr_secret_certificate_start_seconds{secret=\"($it.name)\"} ($it.start)" })
          "# HELP idr_secret_certificate_expiry_seconds When the certificate in a secret expires, in seconds since the epoch."
          "# TYPE idr_secret_certificate_expiry_seconds gauge"
          ...($measured | each {|it| $"idr_secret_certificate_expiry_seconds{secret=\"($it.name)\"} ($it.end)" })
          ""
        ] | str join "\n" | save --force $"($output).new"
        ^chmod 0644 $"($output).new"
        ^mv -T $"($output).new" $output
      }
    '';
in {
  metrics = "/run/${directory}/metrics.prom";
  service = {
    description = "Measure when the certificates among the secrets expire";
    # At boot, after each deployment, and daily.
    wantedBy = ["multi-user.target" "sysinit-reactivation.target"];
    after = ["idr-secrets.service" "sysinit-reactivation.target"];
    serviceConfig = top.idr-lib.hardening.service {
      Type = "oneshot";
      DynamicUser = false;
      CapabilityBoundingSet = ["CAP_DAC_READ_SEARCH"];
      PrivateNetwork = true;
      RuntimeDirectory = directory;
      RuntimeDirectoryPreserve = true;
      ExecStart = "${measure} ${list} /run/${directory}/metrics.prom";
    };
  };
  timer = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "1h";
    };
  };
}
