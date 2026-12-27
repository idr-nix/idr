# Convert the conveniences offered by the workload module to the same argv
# contract as a custom check. Every executable and probe setting is in the
# generation's closure, so a running workload keeps its own checks.
{
  lib,
  pkgs,
  startupCheck ? null,
}: checks: let
  quote = lib.escapeShellArg;
  endpoint = host:
    (
      if host == "mesh"
      then ''
        host=$(${lib.getExe' pkgs.iproute2 "ip"} -j -6 address show dev idr-mesh | ${lib.getExe pkgs.jq} -er '
          [.[] | .addr_info[] | select(.scope == "global" and .prefixlen == 128) | .local]
          | if length == 1 then .[0] else error("mesh address unavailable") end')
      ''
      else ''host=${quote host}''
    )
    + ''

      case "$host" in
        *:*) authority="[$host]" ;;
        *) authority="$host" ;;
      esac
    '';
  shell = name: host: body: [
    (toString (pkgs.writeShellScript "idr-mesh-check-${name}" (''
        set -euo pipefail
      ''
      + endpoint host
      + body)))
  ];
  helpers = {
    http = name: h:
      shell name h.host ''
        status=$(${lib.getExe pkgs.curl} -q --globoff --noproxy '*' --silent --show-error --output /dev/null \
          --write-out '%{http_code}' -- "${
          if h.tls
          then "https"
          else "http"
        }://$authority:${toString h.port}"${quote h.path})
        [[ $status == ${toString h.status} ]]
      '';
    tcp = name: c:
      shell name c.host ''
        exec ${lib.getExe' pkgs.netcat-openbsd "nc"} -z -- "$host" ${toString c.port}
      '';
    grpc = name: g:
      shell name g.host ''
        exec ${lib.getExe pkgs.grpc-health-probe} -addr="$authority:${toString g.port}" -service=${quote g.service} \
          -connect-timeout=${toString g.timeoutSeconds}s -rpc-timeout=${toString g.timeoutSeconds}s
      '';
    dns = name: d:
      shell name d.host ''
        ${lib.getExe' pkgs.bind.dnsutils "dig"} "@$host" -p ${toString d.port} +tries=1 +time=${toString d.timeoutSeconds} +nocmd +noall +comments +answer \
          ${quote d.name} ${quote d.type} | ${lib.getExe pkgs.gawk} -v type=${quote d.type} '
          /^;; ->>HEADER<<-/ && /status: NOERROR,/ { good=1 }
          !/^;/ && $4 == type { answer=1 }
          END { exit !(good && answer) }'
      '';
  };
  settings = lib.mapAttrs (name: probe: let
    set = builtins.filter (kind: probe.${kind} != null) (["exec"] ++ builtins.attrNames helpers);
    kind = builtins.head set;
  in
    assert lib.assertMsg (builtins.match "[a-z0-9][a-z0-9-]{0,63}" name != null) "idr.mesh.healthChecks: invalid check name '${name}'.";
    assert lib.assertMsg (builtins.length set == 1) "idr.mesh.healthChecks.${name} needs exactly one of exec, http, tcp, grpc, or dns."; {
      inherit (probe) intervalSeconds timeoutSeconds successThreshold failureThreshold required;
      exec =
        if kind == "exec"
        then probe.exec
        else helpers.${kind} name (probe.${kind} // {inherit (probe) timeoutSeconds;});
    })
  checks;
in
  # Peers read a bounded health report. Reserve room for its envelope.
  assert lib.assertMsg (builtins.stringLength (builtins.toJSON (builtins.mapAttrs (_: _: "unknown") checks)) <= 64000) "idr.mesh.healthChecks has too many names for a peer report.";
    pkgs.writeText "idr-mesh-health-checks.json" (builtins.toJSON {
      checks = settings;
      inherit startupCheck;
    })
