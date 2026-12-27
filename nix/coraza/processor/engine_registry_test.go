package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestEngineRegistryColdSwitch(t *testing.T) {
	root := t.TempDir()
	first := strings.Repeat("a", 64)
	second := strings.Repeat("b", 64)
	old, err := openEngineRegistry(root, first)
	if err != nil {
		t.Fatal(err)
	}
	// Both the flat legacy layout and the previous engine contain a saved
	// rule that the new compiler cannot load. Its digest and marker are valid.
	incompatible := asJSON(t, manifest{Policies: map[string]policy{
		"old": {Mode: "block", AfterCRS: []string{"ObsoleteRuleDirective yes"}},
	}})
	key := digest(incompatible)
	for _, dir := range []string{root, old.dir} {
		if err := os.WriteFile(filepath.Join(dir, key+".json"), incompatible, 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "current"), []byte(key+"\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := openRegistry(dir); err == nil {
			t.Fatal("the old rules unexpectedly loaded on the current engine")
		}
	}
	note := filepath.Join(old.engines, "notes")
	if err := os.Mkdir(note, 0700); err != nil {
		t.Fatal(err)
	}
	r, err := openEngineRegistry(root, second)
	if err != nil {
		t.Fatal(err)
	}
	if err := r.load(incompatible, true); err == nil {
		t.Fatal("accepted an invalid replacement")
	}
	generation := asJSON(t, manifest{Policies: map[string]policy{
		"new": {Mode: "block", AfterCRS: []string{headerRule}},
	}})
	if err := r.load(generation, false); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(old.dir, "current")); err != nil {
		t.Fatalf("retired an engine before the cold replacement: %v", err)
	}
	if err := r.load(generation, true); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(old.dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("retired engine still present: %v", err)
	}
	for _, kept := range []string{filepath.Join(root, key+".json"), filepath.Join(root, "current"), note} {
		if _, err := os.Stat(kept); err != nil {
			t.Fatalf("lost unrelated or legacy state: %v", err)
		}
	}
	// An independent restart under the same engine resumes enforcement.
	r, err = openEngineRegistry(root, second)
	if err != nil {
		t.Fatal(err)
	}
	p := r.snapshot.Load().hot["new"]
	if p == nil {
		t.Fatal("active policy missing after restarting the current engine")
	}
	verdict(t, exchangeFor(t, p), request("GET", "/", true, "x-test", "marker"), 403)
	// The gateway still calls the policies of the engine before a rollback.
	r, err = openEngineRegistry(root, first)
	if err != nil {
		t.Fatal(err)
	}
	p, err = r.lookup(r.snapshot.Load(), "new")
	if err != nil {
		t.Fatal(err)
	}
	verdict(t, exchangeFor(t, p), request("GET", "/", true, "x-test", "marker"), 403)
}
