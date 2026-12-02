package main

import "testing"

const responseMarkerRule = `SecRule RESPONSE_BODY "@contains result-marker" "id:10001,phase:4,deny,status:403,log"`

func TestResponseMediaTypePreservesHeader(t *testing.T) {
	const media = "Application/JSON ; Charset=Utf-8"
	const preserveHeader = `SecRule RESPONSE_HEADERS:Content-Type "!@streq Application/JSON ; Charset=Utf-8" "id:10002,phase:3,deny,status:409,log"`
	p := mustCompile(t, policy{Mode: "block", ResponseBody: true, AfterCRS: []string{responseMarkerRule, preserveHeader}})
	e := exchangeFor(t, p)
	verdict(t, e, request("GET", "/", true), 0)
	verdict(t, e, responseHeaders(media), 0)
	verdict(t, e, responseBody([]byte(`{"value":"result-marker"}`)), 403)
}

func TestCustomResponseMediaTypes(t *testing.T) {
	p := mustCompile(t, policy{
		Mode: "block", ResponseBody: true, AfterCRS: []string{"SecResponseBodyMimeType Application/Vnd.Idr+JSON", responseMarkerRule},
	})
	// The custom directive replaces the built-in selection. Its tokens also
	// follow the HTTP case-insensitive media type semantics.
	for _, test := range []struct {
		media  string
		status int
	}{
		{"application/vnd.idr+json\t; charset=UTF-8", 403},
		{"Application/JSON; charset=UTF-8", 0},
	} {
		e := exchangeFor(t, p)
		verdict(t, e, request("GET", "/", true), 0)
		verdict(t, e, responseHeaders(test.media), 0)
		verdict(t, e, responseBody([]byte(`{"value":"result-marker"}`)), test.status)
	}
}
