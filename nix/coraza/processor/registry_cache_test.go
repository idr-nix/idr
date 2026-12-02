package main

import (
	"fmt"
	"testing"
)

func TestServingPoliciesStayWarmAfterFailedGatewayDeployments(t *testing.T) {
	dir := t.TempDir()
	r, err := openRegistry(dir)
	if err != nil {
		t.Fatal(err)
	}
	const applications = 7
	generation := func(version int) manifest {
		m := manifest{Policies: make(map[string]policy)}
		for i := range applications {
			id := fmt.Sprintf("app-%d-version-%d", i, version)
			rule := fmt.Sprintf(`SecRule REQUEST_HEADERS:X-Revision "@streq %s" "id:10101,phase:1,deny"`, id)
			m.Policies[id] = policy{Mode: "block", AfterCRS: []string{rule}}
		}
		return m
	}
	// The first generation is serving. Later candidates compile but the
	// gateway refuses them for reasons outside the processor.
	for version := range 4 {
		if err := r.load(asJSON(t, generation(version)), false); err != nil {
			t.Fatal(err)
		}
	}
	r, err = openRegistry(dir)
	if err != nil {
		t.Fatal(err)
	}
	var wafs [applications]*compiledPolicy
	lookup := func(version, app int) *compiledPolicy {
		t.Helper()
		id := fmt.Sprintf("app-%d-version-%d", app, version)
		p, err := r.lookup(r.snapshot.Load(), id)
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	for i := range applications {
		wafs[i] = lookup(0, i)
	}
	for i := range applications {
		if wafs[i] != lookup(0, i) {
			t.Fatalf("recompiled the already-warm serving policy of application %d", i)
		}
	}
	for version := 1; version <= 2; version++ {
		for app := range applications {
			lookup(version, app)
		}
	}
	if len(r.stale) > applications {
		t.Fatalf("kept %d retired engines despite each generation having only %d policies", len(r.stale), applications)
	}
}
