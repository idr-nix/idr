package main

import (
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"

	"github.com/corazawaf/coraza/v3/experimental/plugins/plugintypes"
	"github.com/corazawaf/coraza/v3/types"
	core "github.com/envoyproxy/go-control-plane/envoy/config/core/v3"
	mode "github.com/envoyproxy/go-control-plane/envoy/extensions/filters/http/ext_proc/v3"
	ext "github.com/envoyproxy/go-control-plane/envoy/service/ext_proc/v3"
	httpcode "github.com/envoyproxy/go-control-plane/envoy/type/v3"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/structpb"
)

type processor struct {
	ext.UnimplementedExternalProcessorServer
	registry *registry
}

type selection struct {
	policyID string
	caller   string
}

func parseEndpoint(s string) (netip.Addr, int) {
	if ap, err := netip.ParseAddrPort(s); err == nil {
		return ap.Addr().Unmap().WithZone(""), int(ap.Port())
	}
	ip, _ := netip.ParseAddr(strings.Trim(s, "[]"))
	return ip.Unmap().WithZone(""), 0
}

func (c *catalog) selectPolicies(md metadata.MD) ([]selection, error) {
	value := func(key string) string {
		return strings.Join(md.Get(key), ",")
	}
	var selected []selection
	if id := value("idr-coraza-policy"); id != "" {
		if _, ok := c.policies[id]; !ok {
			return nil, errors.New("unknown Coraza policy")
		}
		selected = append(selected, selection{policyID: id})
	}
	if id := value("idr-coraza-callers"); id != "" {
		source, _ := parseEndpoint(value("idr-coraza-source"))
		for _, caller := range c.groups[id] {
			if caller.prefix.Contains(source) {
				if len(selected) == 1 && selected[0].policyID == caller.policy {
					selected[0].caller = caller.prefix.String()
					return selected, nil
				}
				return append(selected, selection{caller.policy, caller.prefix.String()}), nil
			}
		}
		return nil, errors.New("unrecognized Coraza caller group or source")
	}
	if len(selected) == 0 {
		return nil, errors.New("missing Coraza policy selection")
	}
	return selected, nil
}

type exchange struct {
	policy            *compiledPolicy
	tx                types.Transaction
	logger            *slog.Logger
	upgrade           bool
	method            string
	protocol          string
	request, response bodyInfo
	// A phase advances only after that direction's headers or complete buffered
	// body has been inspected, including empty bodies and header-only routes.
	phase int
}

// A partial buffer can end before more body bytes or HTTP trailers. Use
// Content-Length when available; otherwise do not claim the prefix was the
// entire body unless the proxy explicitly marked its end.
type bodyInfo struct {
	declared int64
	partial  bool
}

func contentLength(headers *core.HeaderMap) int64 {
	size, err := strconv.ParseInt(headerValue(headers, "content-length"), 10, 64)
	if err != nil {
		return -1
	}
	return size
}

func (e *exchange) bodyPrefix(body *ext.HttpBody, info bodyInfo, side string) ([]byte, bool) {
	data := body.GetBody()
	limit := e.policy.settings.limit(side == "response")
	if e.policy.settings.rejects(side == "response") && (len(data) > limit || info.declared > int64(len(data))) {
		return nil, false
	}
	size := min(len(data), limit)
	if len(data) > size || info.declared > int64(size) ||
		(info.partial && !body.GetEndOfStream() && info.declared < 0) {
		e.logger.Info("Coraza inspected a body prefix", "body", side, "inspected_bytes", size)
		if side == "request" {
			// Coraza then accepts multipart that ends early, as after its own
			// limit. JSON would still fail the base rule for parse errors.
			e.tx.(plugintypes.TransactionState).Variables().InboundDataError().(interface{ Set(string) }).Set("1")
			e.tx.(interface{ RemoveRuleByID(int) }).RemoveRuleByID(200002)
		}
	}
	return data[:size], true
}

func (p *processor) Process(stream ext.ExternalProcessor_ProcessServer) error {
	md, _ := metadata.FromIncomingContext(stream.Context())
	snapshot := p.registry.snapshot.Load()
	selections, err := snapshot.selectPolicies(md)
	if err != nil {
		slog.Error("Coraza policy selection failed", "reason", err.Error())
		return status.Error(codes.FailedPrecondition, err.Error())
	}
	exchanges := make([]*exchange, 0, len(selections))
	for _, s := range selections {
		policy, err := p.registry.lookup(snapshot, s.policyID)
		if err != nil {
			slog.Error("Coraza could not restore a selected policy")
			return status.Error(codes.FailedPrecondition, "Coraza policy unavailable")
		}
		logger := slog.With("policy", s.policyID, "mode", policy.settings.Mode,
			"direction", strings.Join(md.Get("idr-coraza-direction"), ","), "service", strings.Join(md.Get("idr-coraza-service"), ","))
		if s.caller != "" {
			logger = logger.With("caller", s.caller)
		}
		e := &exchange{policy: policy, tx: policy.waf.NewTransaction(), logger: logger, upgrade: strings.Join(md.Get("idr-coraza-upgrade"), ",") == "true"}
		policy.loggers.Store(e.tx.ID(), logger)
		defer e.close()
		exchanges = append(exchanges, e)
	}
	for {
		msg, err := stream.Recv()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		var response *ext.ProcessingResponse
		finished := true
		for _, e := range exchanges {
			response, err = e.inspect(msg)
			if err != nil {
				// Coraza parser errors can contain matched values, headers or a
				// body. Keep those out of gRPC status, the journal and local replies.
				e.logger.Error("Coraza inspection failed", "phase", e.phase)
				return status.Error(codes.Internal, "Coraza inspection failed")
			}
			if response.GetImmediateResponse() != nil {
				break
			}
			if e.phase != 4 {
				finished = false
			}
		}
		if err := stream.Send(response); err != nil {
			return err
		}
		// Acknowledge the final callback before closing the gRPC stream. The
		// downstream HTTP exchange can keep streaming for much longer, in
		// particular on SSE and upgraded connections with header-only rules.
		if response.GetImmediateResponse() != nil || finished {
			return nil
		}
	}
}

func (e *exchange) close() {
	e.tx.ProcessLogging()
	e.policy.loggers.Delete(e.tx.ID())
	if err := e.tx.Close(); err != nil {
		e.logger.Error("Coraza transaction cleanup failed")
	}
}

// Agentgateway uses value for pseudoheaders and raw_value for ordinary
// headers. Envoy normally uses raw_value for both.
func headerText(h *core.HeaderValue) string {
	if len(h.GetRawValue()) != 0 {
		return string(h.RawValue)
	}
	return h.GetValue()
}

func headerValue(headers *core.HeaderMap, name string) string {
	for _, field := range headers.GetHeaders() {
		if strings.EqualFold(field.GetKey(), name) {
			return headerText(field)
		}
	}
	return ""
}

func addHeaders(headers *core.HeaderMap, add func(string, string)) map[string]string {
	pseudo := make(map[string]string)
	for _, h := range headers.GetHeaders() {
		key, value := h.GetKey(), headerText(h)
		if strings.HasPrefix(key, ":") {
			pseudo[key] = value
		} else {
			add(key, value)
			if strings.EqualFold(key, "host") {
				pseudo["host"] = value
			}
		}
	}
	return pseudo
}

func (e *exchange) addResponseHeader(key, value string) {
	if !strings.EqualFold(key, "Content-Type") {
		e.tx.AddResponseHeader(key, value)
		return
	}
	// Coraza 3.8 compares the media type byte-for-byte when deciding whether
	// to inspect a response body. HTTP type/subtype tokens are case-insensitive.
	media, _, _ := strings.Cut(value, ";")
	canonical := strings.ToLower(strings.Trim(media, " \t"))
	if media == canonical {
		e.tx.AddResponseHeader(key, value)
		return
	}
	e.tx.AddResponseHeader(key, canonical+value[len(media):])
	// The derived RESPONSE_CONTENT_TYPE selects the body processor. Restore
	// the original field in RESPONSE_HEADERS for rules that inspect wire values.
	if state, ok := e.tx.(plugintypes.TransactionState); ok {
		headers := state.Variables().ResponseHeaders()
		headers.SetIndex(key, len(headers.Get(key))-1, value)
	}
}

func endpoint(fields map[string]*structpb.Value, side string) (string, int) {
	ip, port := parseEndpoint(fields[side+".address"].GetStringValue())
	if !ip.IsValid() {
		return "", 0
	}
	if port == 0 {
		v := fields[side+".port"]
		if v.GetStringValue() != "" {
			port, _ = strconv.Atoi(v.GetStringValue())
		} else {
			port = int(v.GetNumberValue())
		}
	}
	return ip.String(), port
}

func (e *exchange) startRequest(msg *ext.ProcessingRequest, h *ext.HttpHeaders) (*types.Interruption, error) {
	if e.phase != 0 {
		return nil, errors.New("unexpected request headers")
	}
	fields := make(map[string]*structpb.Value)
	// Envoy keys attributes by the configured filter name, including custom
	// instance names. Agentgateway uses envoy.filters.http.ext_proc.
	for _, namespace := range msg.GetAttributes() {
		for key, value := range namespace.GetFields() {
			fields[key] = value
		}
	}
	client, clientPort := endpoint(fields, "source")
	server, serverPort := endpoint(fields, "destination")
	e.tx.ProcessConnection(client, clientPort, server, serverPort)
	e.protocol = fields["request.protocol"].GetStringValue()
	pseudo := addHeaders(h.GetHeaders(), e.tx.AddRequestHeader)
	host := pseudo["host"]
	if authority := pseudo[":authority"]; authority != "" {
		if host == "" {
			e.tx.AddRequestHeader("Host", authority)
		}
		host = authority
	}
	serverName := host
	if hostname, _, err := net.SplitHostPort(host); err == nil {
		serverName = hostname
	}
	e.tx.SetServerName(serverName)
	method, path := pseudo[":method"], pseudo[":path"]
	if path == "" && method == http.MethodConnect {
		// The authority form as a path, which parses also for an address:
		// Go reads "192.0.2.1:443" as a URL with an invalid scheme, which
		// Coraza's base rules deny as unparsable.
		path = "//" + host
	}
	if method == "" || path == "" {
		return nil, errors.New("missing HTTP method or path")
	}
	e.method = method
	e.tx.ProcessURI(path, method, e.protocol)
	e.phase = 1
	if interrupt := e.tx.ProcessRequestHeaders(); interrupt != nil {
		return interrupt, nil
	}
	if h.GetEndOfStream() || !e.policy.settings.RequestBody || e.upgrade {
		return e.finishRequest(nil)
	}
	return nil, nil
}

func (e *exchange) finishRequest(body []byte) (*types.Interruption, error) {
	if e.phase != 1 {
		return nil, errors.New("unexpected request body")
	}
	e.phase = 2
	if len(body) != 0 {
		if interrupt, _, err := e.tx.WriteRequestBody(body); interrupt != nil || err != nil {
			return interrupt, err
		}
	}
	return e.tx.ProcessRequestBody()
}

func (e *exchange) startResponse(h *ext.HttpHeaders) (*types.Interruption, error) {
	code, err := strconv.Atoi(headerValue(h.GetHeaders(), ":status"))
	if err != nil || code < 100 || code > 599 {
		return nil, errors.New("invalid response status")
	}
	// Informational responses such as 100 Continue do not end the request.
	if code < 200 && code != http.StatusSwitchingProtocols && e.phase <= 2 {
		return nil, nil
	}
	// A confirmed protocol switch ends the HTTP handshake. Data on the
	// upgraded connection does not belong to either HTTP body.
	if code == http.StatusSwitchingProtocols && e.phase == 1 {
		if interrupt, err := e.finishRequest(nil); interrupt != nil || err != nil {
			return interrupt, err
		}
	}
	// With BUFFERED, Envoy can reject an oversized upload before sending
	// its body to the processor. Inspect this error response directly; the
	// unavailable request body never reached the application.
	// A preceding HTTP filter can also produce a local reply before this
	// filter ever sees request headers. Such streams start in phase zero.
	if e.phase != 0 && e.phase != 2 && !(e.phase == 1 && code >= 400) {
		return nil, errors.New("unexpected response headers")
	}
	addHeaders(h.GetHeaders(), e.addResponseHeader)
	e.phase = 3
	if interrupt := e.tx.ProcessResponseHeaders(code, e.protocol); interrupt != nil {
		return interrupt, nil
	}
	// HEAD and 304 may legitimately carry the length of the representation
	// that a GET would return, even though this response has no body.
	bodyless := e.method == http.MethodHead || code == http.StatusSwitchingProtocols || code == http.StatusNoContent || code == http.StatusNotModified
	if h.GetEndOfStream() || !e.policy.settings.ResponseBody || e.upgrade || bodyless {
		return e.finishResponse(nil)
	}
	return nil, nil
}

func (e *exchange) finishResponse(body []byte) (*types.Interruption, error) {
	if e.phase != 3 {
		return nil, errors.New("unexpected response body")
	}
	e.phase = 4
	if len(body) != 0 && e.tx.IsResponseBodyProcessable() {
		if interrupt, _, err := e.tx.WriteResponseBody(body); interrupt != nil || err != nil {
			return interrupt, err
		}
	}
	return e.tx.ProcessResponseBody()
}

func immediate(code int) *ext.ProcessingResponse {
	return &ext.ProcessingResponse{Response: &ext.ProcessingResponse_ImmediateResponse{
		ImmediateResponse: &ext.ImmediateResponse{Status: &httpcode.HttpStatus{Code: httpcode.StatusCode(code)}},
	}}
}

func (e *exchange) rejectBody(side string, phase, code int, declared int64, received int) *ext.ProcessingResponse {
	log := e.logger.With("body", side, "phase", phase, "status", code, "limit_bytes", e.policy.settings.limit(side == "response"))
	if declared >= 0 {
		log = log.With("declared_bytes", declared)
	}
	if received >= 0 {
		log = log.With("received_bytes", received)
	}
	log.Warn("Coraza rejected body size")
	return immediate(code)
}

func (e *exchange) inspect(msg *ext.ProcessingRequest) (*ext.ProcessingResponse, error) {
	response := &ext.ProcessingResponse{}
	var interrupt *types.Interruption
	var err error
	switch m := msg.GetRequest().(type) {
	case *ext.ProcessingRequest_RequestHeaders:
		e.request.declared = contentLength(m.RequestHeaders.GetHeaders())
		if pc := msg.GetProtocolConfig(); pc != nil && !e.upgrade {
			e.request.partial = pc.GetRequestBodyMode() == mode.ProcessingMode_BUFFERED_PARTIAL
			e.response.partial = pc.GetResponseBodyMode() == mode.ProcessingMode_BUFFERED_PARTIAL
			// A part of a body cannot show that all of it is within the limit.
			settings := e.policy.settings
			if (settings.RequestBody && settings.rejects(false) && pc.GetRequestBodyMode() != mode.ProcessingMode_BUFFERED) ||
				(settings.ResponseBody && settings.rejects(true) && pc.GetResponseBodyMode() != mode.ProcessingMode_BUFFERED) {
				return nil, errors.New("rejecting bodies above the limit requires full buffered bodies")
			}
		}
		if e.policy.settings.rejects(false) && e.policy.settings.RequestBody && e.request.declared > int64(e.policy.settings.limit(false)) && !e.upgrade && !m.RequestHeaders.GetEndOfStream() {
			return e.rejectBody("request", 1, http.StatusRequestEntityTooLarge, e.request.declared, -1), nil
		}
		interrupt, err = e.startRequest(msg, m.RequestHeaders)
		response.Response = &ext.ProcessingResponse_RequestHeaders{RequestHeaders: &ext.HeadersResponse{}}
	case *ext.ProcessingRequest_RequestBody:
		if e.policy.settings.RequestBody && !e.upgrade && !(e.phase == 2 && len(m.RequestBody.GetBody()) == 0) {
			body, ok := e.bodyPrefix(m.RequestBody, e.request, "request")
			if !ok {
				return e.rejectBody("request", 2, http.StatusRequestEntityTooLarge, e.request.declared, len(m.RequestBody.GetBody())), nil
			}
			interrupt, err = e.finishRequest(body)
		}
		// Agentgateway treats an absent CommonResponse as end-of-stream even
		// when a fully buffered request still has trailers. An explicit
		// CONTINUE leaves the bytes intact and permits the trailer callback.
		response.Response = &ext.ProcessingResponse_RequestBody{RequestBody: &ext.BodyResponse{Response: &ext.CommonResponse{}}}
	case *ext.ProcessingRequest_RequestTrailers:
		// The buffer can consist solely of trailers.
		if e.phase == 1 {
			interrupt, err = e.finishRequest(nil)
		}
		response.Response = &ext.ProcessingResponse_RequestTrailers{RequestTrailers: &ext.TrailersResponse{}}
	case *ext.ProcessingRequest_ResponseHeaders:
		e.response.declared = contentLength(m.ResponseHeaders.GetHeaders())
		interrupt, err = e.startResponse(m.ResponseHeaders)
		response.Response = &ext.ProcessingResponse_ResponseHeaders{ResponseHeaders: &ext.HeadersResponse{}}
	case *ext.ProcessingRequest_ResponseBody:
		if e.policy.settings.ResponseBody && !e.upgrade && !(e.phase == 4 && len(m.ResponseBody.GetBody()) == 0) {
			body, ok := e.bodyPrefix(m.ResponseBody, e.response, "response")
			if !ok {
				return e.rejectBody("response", 4, http.StatusBadGateway, e.response.declared, len(m.ResponseBody.GetBody())), nil
			}
			interrupt, err = e.finishResponse(body)
		}
		response.Response = &ext.ProcessingResponse_ResponseBody{ResponseBody: &ext.BodyResponse{}}
	case *ext.ProcessingRequest_ResponseTrailers:
		if e.phase == 3 {
			interrupt, err = e.finishResponse(nil)
		}
		response.Response = &ext.ProcessingResponse_ResponseTrailers{ResponseTrailers: &ext.TrailersResponse{}}
	default:
		return nil, errors.New("unknown external processing message")
	}
	if err != nil {
		return nil, err
	}
	if interrupt != nil && e.policy.settings.Mode == "block" {
		code := interrupt.Status
		if code < 200 || code > 599 {
			code = http.StatusForbidden
		}
		e.logger.Info("Coraza blocked exchange", "rule_id", interrupt.RuleID, "phase", e.phase, "status", code)
		response := immediate(code)
		if interrupt.Action == "redirect" {
			// Targets come from the deployed rule. Refuse control characters
			// before sending a Location header through either gateway.
			if strings.IndexFunc(interrupt.Data, func(r rune) bool { return r < 32 || r == 127 }) >= 0 {
				return nil, errors.New("invalid Coraza redirect target")
			}
			response.GetImmediateResponse().Headers = &ext.HeaderMutation{SetHeaders: []*core.HeaderValueOption{
				{Header: &core.HeaderValue{Key: "location", RawValue: []byte(interrupt.Data)}},
			}}
		}
		return response, nil
	}
	return response, nil
}
