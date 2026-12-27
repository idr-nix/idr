# `idr-tempo <service> redact ...`: removes traces from the Tempo of a service
# on this machine, as root, and checks that they are gone. Tempo reports success
# as soon as it has planned a redaction, and forgets it without an error when
# its scheduler restarts before the end.
{
  lib,
  linkFarm,
  writers,
  writeText,
  coreutils,
  curl,
  grpcurl,
  systemd,
  util-linux,
}: let
  # What the command uses of Tempo's own definitions.
  tempo = writeText "tempo.proto" ''
    syntax = "proto3";
    package tempopb;

    service BackendScheduler {
      rpc SubmitRedaction(SubmitRedactionRequest) returns (SubmitRedactionResponse);
    }

    message SubmitRedactionRequest {
      repeated bytes trace_ids = 2;
    }

    message SubmitRedactionResponse {
      string batch_id = 1;
      int32 jobs_created = 2;
    }

    service Querier {
      rpc FindTraceByID(TraceByIDRequest) returns (TraceByIDResponse);
    }

    message TraceByIDRequest {
      bytes traceID = 1;
    }

    message TraceByIDResponse {
      Trace trace = 1;
    }

    message Trace {
      repeated bytes resourceSpans = 1;
    }
  '';
  # And of OpenTelemetry's.
  otlp = writeText "otlp.proto" ''
    syntax = "proto3";
    package opentelemetry.proto.collector.trace.v1;

    service TraceService {
      rpc Export(ExportTraceServiceRequest) returns (ExportTraceServiceResponse);
    }

    message ExportTraceServiceRequest {
      repeated ResourceSpans resource_spans = 1;
    }

    message ExportTraceServiceResponse {}

    message ResourceSpans {
      repeated ScopeSpans scope_spans = 2;
    }

    message ScopeSpans {
      repeated Span spans = 2;
    }

    message Span {
      bytes trace_id = 1;
      bytes span_id = 2;
      string name = 5;
      fixed64 start_time_unix_nano = 7;
      fixed64 end_time_unix_nano = 8;
    }
  '';
  protocols = linkFarm "idr-tempo-protocols" {
    "tempo.proto" = tempo;
    "otlp.proto" = otlp;
  };
in
  writers.writeNuBin "idr-tempo" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [coreutils curl grpcurl systemd util-linux])];
  } ''
    # Printed as it is: `error make` would break names and commands at the
    # width of the terminal.
    def fail [message: string] {
      print --stderr $message
      exit 1
    }

    # Asked again for each command, as a deployment can restart the service
    # while a redaction runs.
    def main-pid [service: string] {
      ^systemctl show --property=MainPID --value $"($service).service" | str trim
    }

    ${builtins.readFile ../mesh/replicas.nu}
    # The service's Tempo with its replicas.
    def find-tempo [service: string, tenant: string] {
      let file = $"/etc/system-services/($service)/admin.json"
      let tempo = if ($file | path exists) { open $file } else { {} }
      if $tempo.version? != 1 { fail $"($service) is no Tempo service of this machine." }
      if $tempo.scheduler? == null {
        fail $"($service) belongs to a cluster that idr.tempo.replicas does not manage. Use tempo-cli redact with the address of its backend scheduler."
      }
      if $tempo.tenant? not-in [null $tenant] {
        fail $"($service) runs without multitenancy: a request reaches its one tenant ($tempo.tenant), whichever tenant it names. Give --tenant ($tempo.tenant)."
      }
      let pid = main-pid $service
      if $pid in ["" "0"] {
        fail $"($service) does not run on this machine. Run the command on a machine where it does."
      }
      let replicas = if $tempo.meshId? == null { [{name: $service, address: $tempo.scheduler}] } else {
        mesh-replicas $pid $tempo.meshId $tempo.grpcPort
      }
      $tempo | merge {service: $service, tenant: $tenant, replicas: $replicas}
    }

    def bytes [trace: string] { $trace | decode hex | encode base64 }

    # One gRPC request from the workload's network.
    def call [tempo: record, address: string, method: string, request: record] {
      let options = [
        "-plaintext" "-connect-timeout" "5" "-max-time" "30"
        "-import-path" "${protocols}" "-proto" "tempo.proto" "-proto" "otlp.proto"
        "-H" $"X-Scope-OrgID: ($tempo.tenant)" "-d" "@"
      ]
      let result = $request | to json --raw | ^nsenter --target (main-pid $tempo.service) --mount --net grpcurl ...$options $address $method | complete
      if $result.exit_code == 0 { return {status: 0, answer: ($result.stdout | from json)} }
      # grpcurl exits with 1 without a connection, and otherwise with 64 and
      # the gRPC status.
      let kind = if $result.exit_code == 1 { "unreachable" } else { "failed" }
      {status: $result.exit_code, failure: $"($kind): ($result.stderr | lines | str trim | where $it not-in ["" "ERROR:"] | str join ' ')"}
    }

    const kept = "still in the object storage"

    # Null once queries find nothing of the trace in the object storage, and
    # otherwise why it can still be there.
    def stored [tempo: record, trace: string, deadline: datetime] {
      let seconds = [(($deadline - (date now)) / 1sec) 60.0] | math min
      if $seconds <= 0 { return "not known, as the time ran out" }
      let options = [
        -q --noproxy "*" --globoff --silent --show-error --max-time $"($seconds)"
        --header $"X-Scope-OrgID: ($tempo.tenant)"
        --output /dev/null --write-out "%{http_code} %{size_download}"
      ]
      let result = ^nsenter --target (main-pid $tempo.service) --mount --net curl ...$options $"($tempo.api)/($trace)?mode=blocks" | complete
      # Tempo gives a text with the 404 of a path that it does not serve.
      if $result.stdout == "404 0" { return null }
      let status = $result.stdout | split row " " | first
      if $status == "200" { return $kept }
      $"not known, as Tempo's API answers with ($status) ($result.stderr)" | str trim
    }

    # The traces that can still be in the object storage, each with the reason.
    def remaining [tempo: record, traces: list<string>, deadline: datetime] {
      $traces
      | par-each --keep-order --threads 8 {|trace| {trace: $trace, reason: (stored $tempo $trace $deadline)} }
      | where reason != null
    }

    # Null once the backend scheduler has the redaction, and otherwise why it
    # can take it later: it takes one of a tenant at a time and holds it for
    # some minutes after its end, or is moving to another machine.
    def submit [tempo: record, traces: list<string>] {
      let result = call $tempo $tempo.scheduler tempopb.BackendScheduler/SubmitRedaction {trace_ids: ($traces | each {|trace| bytes $trace })}
      match $result.status {
        0 => { print $"The backend scheduler took the redaction ($result.answer.batchId), blocks to search: ($result.answer.jobsCreated? | default 0)." }
        # NotFound, while its list lacks the tenant's first blocks, AlreadyExists,
        # Unavailable, and no connection.
        1 | 69 | 70 | 78 => $result.failure
        _ => { fail $"The backend scheduler refuses the redaction: ($result.failure)" }
      }
    }

    # Writes a trace of its own. Once queries find it in the object storage,
    # they find there what Tempo took before it: the block-builder writes the
    # spans of all traces in the order in which Kafka took them, and without
    # Kafka a live-store drops a trace only after it wrote it. Queries learn of
    # a block at the next poll, so until then they can miss a trace that no
    # live-store has any more.
    def mark [tempo: record] {
      let trace = random uuid | str replace --all "-" ""
      let now = date now | into int | into string
      let span = {
        traceId: (bytes $trace)
        spanId: (bytes ($trace | str substring 0..15))
        name: "idr-tempo redact"
        startTimeUnixNano: $now
        endTimeUnixNano: $now
      }
      let result = call $tempo $tempo.otlp opentelemetry.proto.collector.trace.v1.TraceService/Export {resourceSpans: [{scopeSpans: [{spans: [$span]}]}]}
      {trace: $trace, failure: $result.failure?}
    }

    # Those of the replicas whose live-store does not return the marker. A
    # live-store answers queries also while it cannot read from Kafka, and
    # returns what it reads later.
    def unread [tempo: record, marker: string] {
      par-each --keep-order {|replica|
        let result = call $tempo $replica.address tempopb.Querier/FindTraceByID {traceID: (bytes $marker)}
        if ($result | get --optional answer.trace | is-empty) { $replica }
      } | compact
    }

    # The replicas that do not say whether they keep one of the traces among
    # their recent ones. It ends the command when one does: the spans may not be
    # in the object storage yet, or in a block that the scheduler does not know,
    # which a redaction would leave.
    def silent [tempo: record, traces: list<string>, deadline: datetime, outcome: string, again: string] {
      let replicas = $tempo.replicas | par-each --keep-order {|replica|
        mut recent = []
        for trace in $traces {
          if (date now) > $deadline { return ($replica | merge {failure: "not asked about each trace in time", recent: $recent}) }
          let result = call $tempo $replica.address tempopb.Querier/FindTraceByID {traceID: (bytes $trace)}
          if $result.status != 0 { return ($replica | merge {failure: $result.failure, recent: $recent}) }
          if ($result.answer.trace? | default {} | is-not-empty) { $recent = $recent | append $trace }
        }
        $replica | merge {failure: null, recent: $recent}
      }
      let recent = $traces | where {|trace| $replicas | any {|replica| $trace in $replica.recent } }
      if ($recent | is-not-empty) {
        for trace in $recent {
          print --stderr $"($trace): among the recent traces of ($replicas | where {|replica| $trace in $replica.recent } | get name | str join ', ')"
        }
        fail $"($outcome): a redaction does not reach recent traces. Tempo drops them from its live-stores some 25 minutes after their last span, with the default live_store.complete_block_timeout. Then run the command again:\n  ($again)"
      }
      $replicas | where failure != null
    }

    def redact [tempo: record, traces: list<string>, timeout: duration, again: string] {
      let deadline = (date now) + $timeout
      silent $tempo $traces $deadline "Nothing was submitted" $again | ignore

      let marker = mark $tempo
      let present = remaining $tempo $traces $deadline | each {|entry| $entry.trace }
      mut left = $present
      # Without replicas, spans do not go through Kafka.
      mut unread = if $tempo.meshId? == null { [] } else { $tempo.replicas }
      mut behind = $marker.failure == null
      mut pending: any = "not submitted yet"
      if $behind {
        let writer = if $tempo.meshId? == null { "live_store.max_block_duration, which is 30 seconds" } else { "block_builder.consume_cycle_duration, which is 5 minutes" }
        print $"Waiting until queries find all earlier spans in the object storage: up to ($writer) by default, and storage.trace.blocklist_poll, which is 5 minutes by default."
      }
      loop {
        $unread = $unread | unread $tempo $marker.trace
        $left = $left | skip while {|trace| (stored $tempo $trace $deadline) == null }
        if $behind { $behind = (stored $tempo $marker.trace $deadline) != $kept }
        if (($left | is-empty) and not $behind) or (date now) > $deadline { break }
        if ($left | is-not-empty) and $pending != null {
          let before = $pending
          $pending = submit $tempo $present
          if $pending == null {
            print "Waiting until queries no longer return the traces: at least twice storage.trace.blocklist_poll, which is 5 minutes by default."
          } else if $pending != $before { print $"Waiting for the backend scheduler: ($pending)" }
        }
        sleep 5sec
      }

      let listed = (stored $tempo $marker.trace ((date now) + 1min)) == $kept
      # Spans that waited in Kafka or came meanwhile bring a trace back.
      let remaining = remaining $tempo $traces ([$deadline ((date now) + 1min)] | math max)
      if ($remaining | is-not-empty) {
        for entry in $remaining { print --stderr $"($entry.trace): ($entry.reason)" }
        fail (if $pending != null and ($left | is-not-empty) { $"The backend scheduler did not take the redaction in time: ($pending)\nRun the command again:\n  ($again)" } else {
          $"These traces are not removed. A restart of the backend scheduler ends a redaction before it is complete, and none covers the spans that Tempo stores after its start. Run the command again, which waits for a redaction that still runs:\n  ($again)"
        })
      }
      # Asked before and after the traces: a querier that restarted and could not
      # read the list of blocks finds none of them, and not the marker either.
      let seen = $marker.failure == null and $listed and (stored $tempo $marker.trace ((date now) + 1min)) == $kept

      let silent = silent $tempo $traces ([$deadline ((date now) + 1min)] | math max) "Spans came during the redaction" $again
      if ($silent | is-not-empty) {
        for replica in $silent { print --stderr $"($replica.name): ($replica.failure)" }
        fail $"The object storage has none of the traces, but these replicas did not say whether they keep them among their recent ones. Run the command again once they answer:\n  ($again)"
      }
      if not $seen {
        let reason = $marker.failure | default $"queries did not find ($marker.trace) in the object storage in time."
        let waiting = if $tempo.meshId? == null { "" } else { ", and spans of them can still wait in Kafka" }
        fail $"Queries find none of the traces in the object storage, but can lack a block that has them($waiting), as the trace that the command wrote after them is missing: ($reason)\nRun the command again:\n  ($again)"
      }
      if ($unread | is-not-empty) {
        fail $"The object storage has none of the traces, but the live-stores of ($unread | get name | str join ', ') can still read spans of them from Kafka, as they did not return the trace that the command wrote after them: ($marker.trace)\nRun the command again:\n  ($again)"
      }
      for trace in $traces { if $trace not-in $present { print $"($trace): not in the object storage" } }
      print "Tempo has none of these traces."
    }

    # Remove traces from a Tempo service, and check that they are gone:
    #
    #   redact  remove the traces with these IDs from the object storage. It
    #           fails and names what is left unless no query returns them any
    #           more. Then run it again
    def main [
      service: string # The Tempo service on this machine, as in system.services.
      command: string # redact.
      ...traces: string # The IDs of the traces, in hexadecimal. Read from standard input when absent, separated by white space.
      --tenant: string # The tenant of the traces.
      --timeout: duration = 30min # How long the command waits for the end of the redaction.
    ] {
      if $command != redact { fail $"($command) is no command: use redact." }
      if $tenant == null { fail "Give the tenant with --tenant." }
      # Tempo ignores a colon and what follows, and acts on the tenant before it.
      if $tenant !~ "^[A-Za-z0-9!._*'()-]{1,150}$" { fail $"No tenant ID: ($tenant)" }
      let piped = $traces | is-empty
      if $piped and (is-terminal --stdin) { fail "Give the trace IDs as arguments or on standard input." }
      let given = if $piped { open --raw /dev/stdin | into string | split row --regex '\s+' | compact --empty } else { $traces }
      let invalid = $given | where $it !~ '^[0-9A-Fa-f]{1,32}$'
      if ($invalid | is-not-empty) { fail $"No trace IDs: ($invalid | str join ', ')" }
      if ($given | is-empty) { fail "Standard input has no trace IDs." }
      # Grafana leaves out the zeros that an ID starts with.
      let traces = $given | str lowercase | fill --alignment right --character "0" --width 32 | uniq
      let again = $"idr-tempo ($service) redact --tenant '($tenant)' (if $piped { '< traces' } else { $traces | str join ' ' })"
      redact (find-tempo $service $tenant) $traces $timeout $again
    }
  ''
