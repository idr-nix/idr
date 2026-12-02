package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	core "github.com/envoyproxy/go-control-plane/envoy/config/core/v3"
	mode "github.com/envoyproxy/go-control-plane/envoy/extensions/filters/http/ext_proc/v3"
	ext "github.com/envoyproxy/go-control-plane/envoy/service/ext_proc/v3"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
	"google.golang.org/grpc/test/bufconn"
	"google.golang.org/protobuf/types/known/structpb"
)

const headerRule = `SecRule REQUEST_HEADERS:X-Test "@streq marker" "id:10001,phase:1,deny,status:403,log"`

func request(method, path string, eos bool, pairs ...string) *ext.ProcessingRequest {
	headers := []*core.HeaderValue{
		{Key: ":method", Value: method}, {Key: ":path", Value: path}, {Key: ":authority", Value: "service.example"},
		{Key: "user-agent", RawValue: []byte("test")}, {Key: "accept", RawValue: []byte("*/*")},
	}
	for i := 0; i < len(pairs); i += 2 {
		headers = append(headers, &core.HeaderValue{Key: pairs[i], RawValue: []byte(pairs[i+1])})
	}
	attrs, _ := structpb.NewStruct(map[string]any{"request.protocol": "HTTP/1.1", "source.address": "[fd00::4]:1234"})
	return &ext.ProcessingRequest{
		Attributes: map[string]*structpb.Struct{"envoy.filters.http.ext_proc": attrs},
		Request: &ext.ProcessingRequest_RequestHeaders{RequestHeaders: &ext.HttpHeaders{
			Headers: &core.HeaderMap{Headers: headers}, EndOfStream: eos,
		}},
	}
}

func requestBody(b []byte) *ext.ProcessingRequest {
	return &ext.ProcessingRequest{Request: &ext.ProcessingRequest_RequestBody{
		RequestBody: &ext.HttpBody{Body: b, EndOfStream: true},
	}}
}

func responseHeaders(mediaType string) *ext.ProcessingRequest {
	return &ext.ProcessingRequest{Request: &ext.ProcessingRequest_ResponseHeaders{ResponseHeaders: &ext.HttpHeaders{
		Headers: &core.HeaderMap{Headers: []*core.HeaderValue{{Key: ":status", Value: "200"}, {Key: "content-type", RawValue: []byte(mediaType)}}},
	}}}
}

func responseBody(b []byte) *ext.ProcessingRequest {
	return &ext.ProcessingRequest{Request: &ext.ProcessingRequest_ResponseBody{
		ResponseBody: &ext.HttpBody{Body: b, EndOfStream: true},
	}}
}

func exchangeFor(t *testing.T, p *compiledPolicy) *exchange {
	t.Helper()
	e := &exchange{policy: p, tx: p.waf.NewTransaction(), logger: slog.New(slog.DiscardHandler)}
	t.Cleanup(e.close)
	return e
}

func mustCompile(t *testing.T, p policy) *compiledPolicy {
	t.Helper()
	compiled, err := compile(p)
	if err != nil {
		t.Fatal(err)
	}
	return compiled
}

func verdict(t *testing.T, e *exchange, m *ext.ProcessingRequest, want int) {
	t.Helper()
	response, err := e.inspect(m)
	if err != nil {
		t.Fatal(err)
	}
	if got := int(response.GetImmediateResponse().GetStatus().GetCode()); got != want {
		t.Fatalf("got immediate response %d, want %d", got, want)
	}
}

func TestRulePhases(t *testing.T) {
	p := mustCompile(t, policy{Mode: "block", RequestBody: true, ResponseBody: true, AfterCRS: []string{
		headerRule,
		`SecRule ARGS:choice "@streq checked" "id:10002,phase:2,deny,log"`,
		`SecRule RESPONSE_BODY "@contains result-marker" "id:10003,phase:4,deny,log"`,
		`SecRule REMOTE_ADDR "@ipMatch fd00::9" "id:10004,phase:1,deny,log"`,
	}})
	verdict(t, exchangeFor(t, p), request("GET", "/", true, "x-test", "ok", "x-test", "marker"), 403)
	verdict(t, exchangeFor(t, p), request("GET", "/?choice=checked", true), 403)
	form := exchangeFor(t, p)
	verdict(t, form, request("POST", "/", false, "content-type", "application/x-www-form-urlencoded"), 0)
	verdict(t, form, requestBody([]byte("choice=checked")), 403)
	resp := exchangeFor(t, p)
	verdict(t, resp, request("GET", "/", true), 0)
	verdict(t, resp, responseHeaders("application/json; charset=utf-8"), 0)
	verdict(t, resp, responseBody([]byte(`{"result":"result-marker"}`)), 403)
	client := request("GET", "/", true)
	client.Attributes["envoy.filters.http.ext_proc"].Fields["source.address"] = structpb.NewStringValue("[fd00::9]:1234")
	verdict(t, exchangeFor(t, p), client, 403)
}

func TestBodyLimit(t *testing.T) {
	p := mustCompile(t, policy{Mode: "block", RequestBody: true, ResponseBody: true})
	verdict(t, exchangeFor(t, p), request("POST", "/", false, "content-length", "1048577"), http.StatusRequestEntityTooLarge)
	for _, size := range []int{bodyLimit, bodyLimit + 1} {
		body := bytes.Repeat([]byte("x"), size)
		e := exchangeFor(t, p)
		verdict(t, e, request("POST", "/", false, "content-type", "text/plain"), 0)
		if size > bodyLimit {
			verdict(t, e, requestBody(body), http.StatusRequestEntityTooLarge)
			e = exchangeFor(t, p)
			verdict(t, e, request("GET", "/", true), 0)
		} else {
			verdict(t, e, requestBody(body), 0)
		}
		verdict(t, e, responseHeaders("text/plain"), 0)
		want := 0
		if size > bodyLimit {
			want = http.StatusBadGateway
		}
		verdict(t, e, responseBody(body), want)
	}
}

func TestDetectAllowsPartialAndOversizedBodies(t *testing.T) {
	p := mustCompile(t, policy{Mode: "detect", RequestBody: true, ResponseBody: true})
	oversize := bytes.Repeat([]byte("x"), 5<<20)
	t.Run("full payload", func(t *testing.T) {
		e := exchangeFor(t, p)
		var logs bytes.Buffer
		e.logger = slog.New(slog.NewJSONHandler(&logs, nil))
		verdict(t, e, request("POST", "/", false, "content-type", "text/plain", "content-length", "5242880"), 0)
		msg := requestBody(oversize)
		verdict(t, e, msg, 0)
		if len(msg.GetRequestBody().Body) != len(oversize) {
			t.Fatal("partial inspection mutated the original request")
		}
		verdict(t, e, responseHeaders("text/plain"), 0)
		verdict(t, e, responseBody(oversize), 0)
		if got := strings.Count(logs.String(), `"inspected_bytes":1048576`); got != 2 {
			t.Fatalf("expected two bounded inspections, got %q", logs.String())
		}
	})
	t.Run("native prefix", func(t *testing.T) {
		for _, length := range []string{"", "1048576"} {
			e := exchangeFor(t, p)
			var logs bytes.Buffer
			e.logger = slog.New(slog.NewJSONHandler(&logs, nil))
			h := request("POST", "/", false, "content-type", "text/plain")
			if length != "" {
				h.GetRequestHeaders().Headers.Headers = append(h.GetRequestHeaders().Headers.Headers, &core.HeaderValue{Key: "content-length", Value: length})
			}
			h.ProtocolConfig = &ext.ProtocolConfiguration{RequestBodyMode: mode.ProcessingMode_BUFFERED_PARTIAL}
			verdict(t, e, h, 0)
			prefix := requestBody(oversize[:bodyLimit])
			prefix.GetRequestBody().EndOfStream = false
			verdict(t, e, prefix, 0)
			// EndOfStream can be false solely because trailers follow. A
			// matching Content-Length confirms the entire body was inspected.
			got := strings.Contains(logs.String(), "inspected a body prefix")
			if got != (length == "") {
				t.Fatalf("incorrect completeness for length %q: %s", length, logs.String())
			}
		}
	})
}

func TestEarlyResponse(t *testing.T) {
	p := mustCompile(t, policy{Mode: "block", RequestBody: true})
	e := exchangeFor(t, p)
	verdict(t, e, request("POST", "/", false, "transfer-encoding", "chunked"), 0)
	reply := responseHeaders("text/plain")
	reply.GetResponseHeaders().Headers.Headers[0].Value = "100"
	verdict(t, e, reply, 0)
	if e.phase != 1 {
		t.Fatal("100 Continue prematurely finished request inspection")
	}
	// Envoy rejects oversized buffered requests before emitting RequestBody.
	reply.GetResponseHeaders().Headers.Headers[0].Value = "413"
	verdict(t, e, reply, 0)
	if e.phase != 4 {
		t.Fatal("local error response did not complete response inspection")
	}
}

func TestResponseOnlyStream(t *testing.T) {
	p := mustCompile(t, policy{Mode: "block", AfterCRS: []string{
		`SecRule RESPONSE_HEADERS:X-Stop "@streq marked" "id:10001,phase:3,deny,status:403,log"`,
	}})
	reply := responseHeaders("text/plain")
	reply.GetResponseHeaders().EndOfStream = true
	reply.GetResponseHeaders().Headers.Headers[0].Value = "418"
	verdict(t, exchangeFor(t, p), reply, 0)
	reply.GetResponseHeaders().Headers.Headers = append(reply.GetResponseHeaders().Headers.Headers, &core.HeaderValue{Key: "x-stop", Value: "marked"})
	verdict(t, exchangeFor(t, p), reply, 403)
}

func TestCRSAndExclusion(t *testing.T) {
	p := policy{Mode: "block", CRS: true}
	verdict(t, exchangeFor(t, mustCompile(t, p)), request("PROPFIND", "/", true), 403)
	p.AfterCRS = []string{"SecRuleRemoveById 911100"}
	verdict(t, exchangeFor(t, mustCompile(t, p)), request("PROPFIND", "/", true), 0)
}

func TestProtectedConfiguration(t *testing.T) {
	for _, d := range []string{
		"SecRuleEngine On", "SecRequestBodyLimitAction ProcessPartial", "SecAuditLog /tmp/not-created",
		"SecAction \"id:10001,phase:1,pass,ctl:ruleEngine=Off\"",
	} {
		if _, err := compile(policy{Mode: "detect", BeforeCRS: []string{d}}); err == nil {
			t.Errorf("accepted incompatible directive %q", d)
		}
	}
}

func asJSON(t *testing.T, m manifest) []byte {
	t.Helper()
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func testProcessor(t *testing.T, m manifest) (ext.ExternalProcessorClient, *registry) {
	t.Helper()
	r, err := openRegistry(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := r.load(asJSON(t, m), false); err != nil {
		t.Fatal(err)
	}
	listener := bufconn.Listen(1 << 20)
	server := grpc.NewServer()
	ext.RegisterExternalProcessorServer(server, &processor{registry: r})
	go server.Serve(listener)
	t.Cleanup(server.Stop)
	cc, err := grpc.NewClient("passthrough:///processor", grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithContextDialer(func(context.Context, string) (net.Conn, error) { return listener.Dial() }))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cc.Close() })
	return ext.NewExternalProcessorClient(cc), r
}

func TestGRPCSelections(t *testing.T) {
	client, _ := testProcessor(t, manifest{Policies: map[string]policy{
		"route": {Mode: "detect", AfterCRS: []string{headerRule}},
		"app":   {Mode: "block", AfterCRS: []string{headerRule}},
	}, CallerGroups: map[string]map[string]string{"callers": {"fd00::/96": "app"}}})
	var logs bytes.Buffer
	previous := slog.Default()
	slog.SetDefault(slog.New(slog.NewJSONHandler(&logs, nil)))
	t.Cleanup(func() { slog.SetDefault(previous) })

	tests := []struct {
		md   []string
		want int
		err  codes.Code
	}{
		{[]string{"idr-coraza-policy", "route"}, 0, codes.OK},
		{[]string{"idr-coraza-policy", "route", "idr-coraza-callers", "callers", "idr-coraza-source", "[fd00::23]:4096"}, 403, codes.OK},
		{[]string{"idr-coraza-policy", "route", "idr-coraza-callers", "callers", "idr-coraza-source", "fd01::1"}, 0, codes.FailedPrecondition},
		{[]string{"idr-coraza-policy", "missing"}, 0, codes.FailedPrecondition},
	}
	for _, tt := range tests {
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		stream, err := client.Process(metadata.NewOutgoingContext(ctx, metadata.Pairs(append(tt.md, "idr-coraza-direction", "ingress", "idr-coraza-service", "app-a")...)))
		if err != nil {
			cancel()
			t.Fatal(err)
		}
		err = stream.Send(request("GET", "/?private-query", true, "authorization", "private-key", "x-test", "marker"))
		if err != nil && err != io.EOF {
			cancel()
			t.Fatal(err)
		}
		result, err := stream.Recv()
		stream.CloseSend()
		cancel()
		if got := status.Code(err); got != tt.err {
			t.Fatalf("gRPC status %v, want %v", got, tt.err)
		}
		if got := int(result.GetImmediateResponse().GetStatus().GetCode()); got != tt.want {
			t.Fatalf("immediate response %d, want %d", got, tt.want)
		}
	}
	logged := logs.String()
	for _, secret := range []string{"private-query", "private-key", "marker"} {
		if strings.Contains(logged, secret) {
			t.Fatalf("journal contains HTTP data %q", secret)
		}
	}
	for _, label := range []string{`"rule_id":10001`, `"phase":1`, `"service":"app-a"`, `"direction":"ingress"`, "fd00::/96"} {
		if !strings.Contains(logged, label) {
			t.Fatalf("journal missing %q: %s", label, logged)
		}
	}
}

func TestRegistryReload(t *testing.T) {
	dir := t.TempDir()
	r, err := openRegistry(dir)
	if err != nil {
		t.Fatal(err)
	}
	first := asJSON(t, manifest{Policies: map[string]policy{"one": {Mode: "block", AfterCRS: []string{headerRule}}}})
	second := asJSON(t, manifest{Policies: map[string]policy{"two": {Mode: "detect"}}})
	invalid := asJSON(t, manifest{Policies: map[string]policy{"three": {Mode: "detect", AfterCRS: []string{"NotADirective yes"}}}})
	if err := r.load(first, false); err != nil {
		t.Fatal(err)
	}
	old := r.snapshot.Load().hot["one"]
	if err := r.load(second, false); err != nil {
		t.Fatal(err)
	}
	if err := r.load(invalid, false); err == nil {
		t.Fatal("published an invalid manifest")
	}
	if r.snapshot.Load().hot["one"] != old {
		t.Fatal("previous generation was recompiled during reload")
	}
	r, err = openRegistry(dir)
	if err != nil {
		t.Fatal(err)
	}
	c := r.snapshot.Load()
	if c.hot["one"] != nil || c.hot["two"] == nil {
		t.Fatalf("unexpected warm policies after restart: %v", c.hot)
	}
	p, err := r.lookup(c, "one")
	if err != nil {
		t.Fatal(err)
	}
	verdict(t, exchangeFor(t, p), request("GET", "/", true, "x-test", "marker"), 403)
	if err := r.load(second, true); err != nil {
		t.Fatal(err)
	}
	r, err = openRegistry(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(r.snapshot.Load().policies) != 1 {
		t.Fatal("retired policy survived a full gateway start")
	}
}
