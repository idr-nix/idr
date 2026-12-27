# `idr-loki <service> <command> ...`: requests to delete logs, for the Loki of
# a service on this machine, as root. Each replica keeps only the requests that
# it receives, and only the replica that currently compacts carries its own
# out, so a request goes to all of them.
{
  lib,
  writers,
  writeTextDir,
  coreutils,
  grpcurl,
  systemd,
  util-linux,
}: let
  # The replicas open their gRPC port to one another, not their HTTP port.
  # Loki serves its HTTP API there too, as this method of dskit's.
  protocol = writeTextDir "httpgrpc.proto" ''
    syntax = "proto3";
    package httpgrpc;

    service HTTP {
      rpc Handle(HTTPRequest) returns (HTTPResponse);
    }

    message HTTPRequest {
      string method = 1;
      string url = 2;
      repeated Header headers = 3;
    }

    message HTTPResponse {
      int32 code = 1;
      repeated Header headers = 2;
      bytes body = 3;
    }

    message Header {
      string key = 1;
      repeated string values = 2;
    }
  '';
in
  writers.writeNuBin "idr-loki" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [coreutils grpcurl systemd util-linux])];
  } ''
    # Printed as it is: `error make` would break names and commands at the
    # width of the terminal.
    def fail [message: string] {
      print --stderr $message
      exit 1
    }

    # A time in the formats that Loki takes, as Unix milliseconds.
    def instant [option: string, text: string] {
      if $text =~ '^\d{10}$' { return (($text | into int) * 1000) }
      if $text !~ '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,3})?(Z|[+-]\d\d:\d\d)$' {
        fail $"($option) takes a time such as 2026-12-27T10:00:00Z, with milliseconds at most, or Unix seconds."
      }
      ($text | into datetime | into int) // 1_000_000
    }

    def rfc3339 [instant: int] {
      let format = if $instant mod 1000 == 0 { "%Y-%m-%dT%H:%M:%SZ" } else { "%Y-%m-%dT%H:%M:%S%.3fZ" }
      $instant * 1_000_000 | into datetime | date to-timezone UTC | format date $format
    }

    ${builtins.readFile ../mesh/replicas.nu}
    # The service's Loki with its replicas.
    def find-loki [service: string, tenant: string] {
      let file = $"/etc/system-services/($service)/admin.json"
      let loki = if ($file | path exists) { open $file } else { {} }
      if $loki.version? != 1 { fail $"($service) is no Loki service of this machine." }
      if $loki.tenant? not-in [null $tenant] {
        fail $"($service) runs without auth_enabled: a request reaches its one tenant ($loki.tenant), whichever tenant it names. Give --tenant ($loki.tenant)."
      }
      let pid = ^systemctl show --property=MainPID --value $"($service).service" | str trim
      if $pid in ["" "0"] {
        fail $"($service) does not run on this machine. Run the command on a machine where it does."
      }
      let replicas = if $loki.address? != null {
        [{name: $service, address: $loki.address}]
      } else if $loki.meshId? == null {
        fail $"($service) belongs to a cluster that idr.loki.replicas does not manage. Send the request to each instance that can run the compactor."
      } else {
        mesh-replicas $pid $loki.meshId $loki.grpcPort
      }
      $loki | merge {service: $service, pid: $pid, replicas: $replicas}
    }

    # One request to Loki's deletion API, from the workload's network. It goes
    # over standard input, because a selector can hold the secret that leaked.
    def call [loki: record, replica: record, tenant: string, method: string, parameters: record] {
      let request = {
        method: $method
        url: $"($loki.path)?($parameters | url build-query)"
        headers: [{key: "X-Scope-OrgID", values: [$tenant]}]
      }
      let options = [
        "-plaintext" "-connect-timeout" "5" "-max-time" "20"
        "-import-path" "${protocol}" "-proto" "httpgrpc.proto"
        "-H" $"X-Scope-OrgID: ($tenant)" "-d" "@"
      ]
      let result = $request | to json --raw | ^nsenter --target $loki.pid --mount --net grpcurl ...$options $replica.address httpgrpc.HTTP/Handle | complete
      if $result.exit_code != 0 {
        # grpcurl exits with 1 without a connection, and otherwise with a
        # number of its own for the gRPC status.
        let kind = if $result.exit_code == 1 { "unreachable" } else { "failed" }
        return {code: null, failure: $"($kind): ($result.stderr | lines | str trim | compact --empty | str join ' ')"}
      }
      let response = $result.stdout | from json
      let body = $response.body? | default "" | decode base64 | decode utf-8 | str trim
      {
        code: $response.code
        failure: (if $response.code >= 300 { $"refused: ($body)" })
        body: $body
        id: ($response.headers? | default [] | where key == "X-Delete-Request-Id" | get --optional 0.values.0)
      }
    }

    # Every replica with the tenant's requests, or with why it gives none. It
    # ends the command, before anything is sent, when the deletion API is off
    # on all of them, or with `every` on one. While a deployment turns it off
    # on one after another, the others still cancel requests.
    def requests [loki: record, tenant: string, --every] {
      let milliseconds = {|seconds| $seconds * 1000 | math round | into int }
      let replicas = $loki.replicas | par-each --keep-order {|replica|
        let answer = call $loki $replica $tenant GET {}
        let requests = if $answer.failure != null { [] } else {
          $answer.body | from json | default [] | each {|request| {
            id: $request.request_id
            selector: $request.query
            start: (do $milliseconds $request.start_time)
            end: (do $milliseconds $request.end_time)
            created: (do $milliseconds $request.created_at)
            status: $request.status
          } }
        }
        $replica | merge {code: $answer.code, failure: $answer.failure, requests: $requests}
      }
      let off = $replicas | where code in [403 404] | get name
      if ($off | is-not-empty) and ($every or ($off | length) == ($replicas | length)) {
        fail $"Nothing was sent: the deletion API is off for the tenant ($tenant) on ($off | str join ', '). It needs limits_config.deletion_mode = \"filter-and-delete\", for all tenants or in the runtime file for this one, and compactor.retention_enabled."
      }
      $replicas
    }

    def same [request: record] {
      where selector == $request.selector and start == $request.start and end == $request.end
    }

    def state [request: record] {
      $"($request.status), request ($request.id) of (rfc3339 ($request.created // 1000 * 1000))"
    }

    # The arguments that name a request in delete and cancel-deletion.
    def range [request: record] {
      $"--start (rfc3339 $request.start) --end (rfc3339 $request.end)"
    }

    def quoted [text: string] {
      $"'($text | str replace --all "'" "'\\'''")'"
    }

    # This command for the same request. A selector that came over standard
    # input stays out of it.
    def invocation [loki: record, command: string, request: record, ...options: string] {
      [
        "idr-loki" $loki.service $command
        ...(if $request.piped { [] } else { [(quoted $request.selector)] })
        "--tenant" (quoted $request.tenant) (range $request) ...$options
        ...(if $request.piped { ["< selector"] } else { [] })
      ] | str join " "
    }

    # Fails when a replica is left, which it names with the reason.
    def finish [loki: record, outcomes: list<any>, advice: string] {
      let left = $outcomes | where failure != null
      let known = $loki.replicas | length
      let short = $known < ($loki.replicationFactor? | default 1)
      if ($left | is-empty) and not $short {
        if $loki.meshId? != null {
          print $"This machine knows ($known) replicas. One that has been down since the machine started is not among them: run the command again once it is back."
        }
        return
      }
      for replica in $left { print --stderr $"($replica.name): ($replica.failure)" }
      if $short {
        print --stderr $"This machine's mesh lists ($known) replicas, and Loki needs at least ($loki.replicationFactor). A replica that has been down since this machine started is not listed."
      }
      fail $advice
    }

    def deletions [loki: record, tenant: string] {
      let replicas = requests $loki $tenant
      let known = $replicas | get requests | flatten | sort-by created | select selector start end | uniq
      let width = $replicas.name | str length | math max
      let answering = $replicas | where failure == null | get name
      if ($known | is-empty) and ($answering | is-not-empty) {
        print $"The tenant ($tenant) has no deletion requests on ($answering | str join ', ')."
      }
      for request in $known {
        print $"(quoted $request.selector) (range $request)"
        for replica in $replicas {
          let own = $replica.requests | same $request | each {|own| state $own }
          let shown = if $replica.failure != null {
            [($replica.failure | split row ":" | first)]
          } else if ($own | is-empty) { ["missing"] } else { $own }
          for line in $shown { print $"  ($replica.name | fill --width $width)  ($line)" }
        }
      }
      finish $loki $replicas "What these replicas hold is not known."
    }

    def delete [loki: record, request: record, options: list<string>] {
      let parameters = {query: $request.selector, start: (rfc3339 $request.start), end: (rfc3339 $request.end)}
        | merge (if ($options | is-empty) { {} } else { {max_interval: $options.1} })
      let outcomes = requests $loki $request.tenant --every | par-each --keep-order {|replica|
        if $replica.failure != null { return $replica }
        let own = $replica.requests | same $request
        if ($own | is-not-empty) { return ($replica | merge {outcome: $"has it: (state $own.0)"}) }
        let answer = call $loki $replica $request.tenant POST $parameters
        $replica | merge {failure: $answer.failure, outcome: $"accepted, request ($answer.id?)"}
      }
      let taken = $outcomes | where failure == null
      for replica in $taken { print $"($replica.name): ($replica.outcome)" }
      # Loki refuses a request before it stores it. After any other failure it
      # can have the request.
      finish $loki $outcomes (if ($outcomes | all {|replica| $replica.failure? | default "" | str starts-with "refused" }) { "No replica took the request." } else {
        let known = if ($taken | is-empty) { "It is not known whether a replica has the request." } else { "The logs can stay in Loki until every replica has the request." }
        $"($known) Send it again with the same range, which gives no replica a second one:\n  (invocation $loki delete $request ...$options)"
      })
      print $"To cancel the request:\n  (invocation $loki cancel-deletion $request)"
    }

    def cancel [loki: record, request: record, options: list<string>] {
      let force = if ($options | is-empty) { {} } else { {force: "true"} }
      let outcomes = requests $loki $request.tenant | par-each --keep-order {|replica|
        if $replica.failure != null { return [$replica] }
        let own = $replica.requests | same $request
        if ($own | is-empty) { return [($replica | merge {outcome: "does not have it"})] }
        $own | each {|own|
          let answer = call $loki $replica $request.tenant DELETE ({request_id: $own.id} | merge $force)
          $replica | merge {failure: $answer.failure, outcome: $"cancelled, request ($own.id)"}
        }
      } | flatten
      let done = $outcomes | where failure == null
      for replica in $done { print $"($replica.name): ($replica.outcome)" }
      finish $loki $outcomes $"The request is known to be cancelled only where a line above says so. For the others:\n  (invocation $loki cancel-deletion $request ...$options)"
      if ($done | all {|replica| $replica.outcome == "does not have it" }) {
        fail "No replica has a request with this selector and range. The command deletions lists them."
      }
    }

    # Requests to delete logs, on every replica of a Loki service:
    #
    #   delete           delete the lines of a selector in a time range. Send
    #                    it again for a replica that was down: the others get
    #                    no second request
    #   deletions        list the tenant's requests with their state on each
    #                    replica: only the replica that compacts processes them
    #   cancel-deletion  cancel the request with this selector and range
    def main [
      service: string # The Loki service on this machine, as in system.services.
      command: string # delete, deletions or cancel-deletion.
      selector?: string # The lines, such as '{source="ssh"} |= "Invalid user"'. Read from standard input when absent, which keeps a leaked secret out of the list of processes.
      --tenant: string # The tenant of the logs.
      --start: string # The start of the range, such as 2026-12-27T10:00:00Z, or Unix seconds.
      --end: string # The end of the range. Now by default for delete.
      --max-interval: string # Loki's max_interval for delete, such as 1h.
      --force # Cancel also after compactor.delete_request_cancel_period, or a request that is processed in part.
    ] {
      if $command not-in [delete deletions cancel-deletion] { fail $"($command) is none of delete, deletions and cancel-deletion." }
      if $tenant == null { fail "Give the tenant with --tenant." }
      # Loki ignores a colon and what follows, and acts on the tenant before it.
      if $tenant !~ "^[A-Za-z0-9!._*'()-]{1,150}$" { fail $"No tenant ID: ($tenant)" }
      if $command != delete and $max_interval != null { fail "--max-interval is for delete." }
      if $command != cancel-deletion and $force { fail "--force is for cancel-deletion." }
      if $command == deletions {
        if $selector != null or $start != null or $end != null { fail "deletions lists all requests of the tenant: give only --tenant." }
        return (deletions (find-loki $service $tenant) $tenant)
      }
      if $start == null { fail "Give the start of the range with --start." }
      if $end == null and $command == cancel-deletion { fail "Give the end of the request's range with --end." }
      let piped = $selector == null
      if $piped and (is-terminal --stdin) { fail "Give the selector as an argument or on standard input." }
      let loki = find-loki $service $tenant
      let request = {
        tenant: $tenant
        piped: $piped
        selector: (if $piped { open --raw /dev/stdin | into string } else { $selector } | str trim)
        start: (instant "--start" $start)
        # Whole seconds, because Loki refuses an end ahead of its own clock.
        end: (if $end == null { (date now | into int) // 1_000_000_000 * 1000 } else { instant "--end" $end })
      }
      if $command == delete {
        delete $loki $request (if $max_interval == null { [] } else { ["--max-interval" $max_interval] })
      } else {
        cancel $loki $request (if $force { ["--force"] } else { [] })
      }
    }
  ''
