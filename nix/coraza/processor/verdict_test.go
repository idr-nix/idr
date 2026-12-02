package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"testing"
	"time"

	core "github.com/envoyproxy/go-control-plane/envoy/config/core/v3"
	ext "github.com/envoyproxy/go-control-plane/envoy/service/ext_proc/v3"
	"google.golang.org/grpc/metadata"
)

func TestBufferedRequestAllowsTrailers(t *testing.T) {
	e := exchangeFor(t, mustCompile(t, policy{Mode: "block", RequestBody: true}))
	verdict(t, e, request("POST", "/", false, "content-type", "text/plain"), 0)
	body := requestBody([]byte("allowed body"))
	body.GetRequestBody().EndOfStream = false
	reply, err := e.inspect(body)
	if err != nil {
		t.Fatal(err)
	}
	ack := reply.GetRequestBody().GetResponse()
	if ack == nil || ack.GetStatus() != ext.CommonResponse_CONTINUE || ack.GetBodyMutation() != nil {
		t.Fatal("buffered request requires an explicit CONTINUE without changing the body")
	}
	trailers := &ext.ProcessingRequest{Request: &ext.ProcessingRequest_RequestTrailers{RequestTrailers: &ext.HttpTrailers{}}}
	reply, err = e.inspect(trailers)
	if err != nil || reply.GetRequestTrailers() == nil || reply.GetRequestTrailers().GetHeaderMutation() != nil {
		t.Fatalf("expected an unmodified trailer acknowledgement: %v", err)
	}
}

func TestReleaseAfterFinalVerdict(t *testing.T) {
	client, r := testProcessor(t, manifest{
		Policies: map[string]policy{
			"headers": {Mode: "block"},
			"body":    {Mode: "block", RequestBody: true, ResponseBody: true, AfterCRS: []string{responseMarkerRule}},
		},
		CallerGroups: map[string]map[string]string{
			"body-caller":    {"fd00::/96": "body"},
			"headers-caller": {"fd00::/96": "headers"},
		},
	})
	for _, test := range []struct {
		name, route, group, body string
		upgrade                  bool
		want                     int
	}{
		{name: "open response", route: "headers"},
		{name: "confirmed switch without gateway marker", route: "body", upgrade: true},
		{name: "caller still needs body", route: "headers", group: "body-caller", body: "result-marker", want: 403},
		{name: "route still needs body", route: "body", group: "headers-caller", body: "allowed body"},
	} {
		t.Run(test.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			md := metadata.Pairs("idr-coraza-policy", test.route)
			if test.group != "" {
				md.Set("idr-coraza-callers", test.group)
				md.Set("idr-coraza-source", "fd00::7")
			}
			stream, err := client.Process(metadata.NewOutgoingContext(ctx, md))
			if err != nil {
				t.Fatal(err)
			}
			step := func(req *ext.ProcessingRequest) *ext.ProcessingResponse {
				t.Helper()
				if err := stream.Send(req); err != nil {
					t.Fatal(err)
				}
				resp, err := stream.Recv()
				if err != nil {
					t.Fatal(err)
				}
				return resp
			}
			if step(request("GET", "/", !test.upgrade)).GetRequestHeaders() == nil {
				t.Fatal("missing request-header verdict")
			}
			// The HTTP client keeps this exchange open, including after the
			// last verdict, and never calls CloseSend on the processor stream.
			headers := responseHeaders("text/event-stream")
			if test.upgrade {
				headers.GetResponseHeaders().Headers.Headers[0].Value = "101"
			}
			if step(headers).GetResponseHeaders() == nil {
				t.Fatal("missing response-header verdict")
			}
			if test.body != "" {
				resp := step(responseBody([]byte(test.body)))
				if got := int(resp.GetImmediateResponse().GetStatus().GetCode()); got != test.want {
					t.Fatalf("unexpected response status %d", got)
				}
				if test.want == 0 && resp.GetResponseBody() == nil {
					t.Fatal("missing response-body verdict")
				}
			}
			if _, err := stream.Recv(); err != io.EOF {
				t.Fatalf("processor did not close after the last verdict: %v", err)
			}
			for id, policy := range r.snapshot.Load().hot {
				policy.loggers.Range(func(_, _ any) bool {
					t.Errorf("retained Coraza transaction for %s", id)
					return false
				})
			}
		})
	}
}

func TestBodyDenialJournal(t *testing.T) {
	p := mustCompile(t, policy{Mode: "block", RequestBody: true, ResponseBody: true})
	oversize := bytes.Repeat([]byte("q"), bodyLimit+1)
	for _, test := range []struct {
		name, side         string
		phase, status      int
		declared, received int
	}{
		{"declared request", "request", 1, 413, bodyLimit + 1, -1},
		{"chunked request", "request", 2, 413, -1, bodyLimit + 1},
		{"buffered response", "response", 4, 502, bodyLimit + 1, bodyLimit + 1},
	} {
		t.Run(test.name, func(t *testing.T) {
			e := exchangeFor(t, p)
			var logs bytes.Buffer
			e.logger = slog.New(slog.NewJSONHandler(&logs, nil)).With("policy", "checked", "direction", "egress", "service", "client")
			switch test.phase {
			case 1:
				verdict(t, e, request("POST", "/private-path", false, "authorization", "private-key", "content-length", "1048577"), test.status)
			case 2:
				verdict(t, e, request("POST", "/private-path", false, "authorization", "private-key"), 0)
				verdict(t, e, requestBody(oversize), test.status)
			case 4:
				verdict(t, e, request("GET", "/private-path", true), 0)
				resp := responseHeaders("text/plain")
				resp.GetResponseHeaders().Headers.Headers = append(resp.GetResponseHeaders().Headers.Headers, &core.HeaderValue{Key: "content-length", Value: "1048577"})
				verdict(t, e, resp, 0)
				verdict(t, e, responseBody(oversize), test.status)
			}
			if bytes.Contains(logs.Bytes(), []byte("private-")) || bytes.Contains(logs.Bytes(), oversize[:8]) {
				t.Fatal("denial log contains HTTP data")
			}
			var entry map[string]any
			dec := json.NewDecoder(&logs)
			if err := dec.Decode(&entry); err != nil {
				t.Fatal(err)
			}
			if err := dec.Decode(new(any)); err != io.EOF {
				t.Fatal("expected a single denial log")
			}
			for key, want := range map[string]any{
				"body": test.side, "phase": float64(test.phase), "status": float64(test.status), "limit_bytes": float64(bodyLimit),
				"policy": "checked", "direction": "egress", "service": "client",
			} {
				if entry[key] != want {
					t.Errorf("%s = %v, want %v", key, entry[key], want)
				}
			}
			for key, want := range map[string]int{"declared_bytes": test.declared, "received_bytes": test.received} {
				v, ok := entry[key]
				if ok != (want >= 0) || ok && v != float64(want) {
					t.Errorf("incorrect %s: %v", key, v)
				}
			}
		})
	}
}
