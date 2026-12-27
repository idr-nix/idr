package main

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Only configuration loads write the catalog. A request acquires one pointer
// and holds its chosen WAFs even across a reload or a failed candidate.
type registry struct {
	dir     string
	engines string // Parent of engine-specific registries, empty for a standalone registry.
	// Called once the gateway has applied its configuration.
	applied  func(draining time.Duration) error
	loadMu   sync.Mutex
	snapshot atomic.Pointer[catalog]
	// Revisions that drain across multiple reloads can still receive requests.
	// Bound their compiled WAFs; their lightweight definitions stay available
	// until the next full gateway start.
	staleMu sync.Mutex
	stale   map[string]*compiledPolicy
	order   []string
}

func (r *registry) lookup(c *catalog, id string) (*compiledPolicy, error) {
	if p := c.hot[id]; p != nil {
		return p, nil
	}
	r.staleMu.Lock()
	defer r.staleMu.Unlock()
	if p := r.stale[id]; p != nil {
		return p, nil
	}
	p, err := compile(c.policies[id])
	if err != nil {
		return nil, err
	}
	// After the processor restarts its warm manifest can be a candidate the
	// gateway refused. Keep enough slots for the gateway's serving manifest.
	if len(r.order) >= max(4, c.largestManifest) {
		delete(r.stale, r.order[0])
		r.order = r.order[1:]
	}
	r.stale[id] = p
	r.order = append(r.order, id)
	return p, nil
}

func digest(data []byte) string {
	return fmt.Sprintf("%x", sha256.Sum256(data))
}

func openRegistry(dir string) (*registry, error) {
	r := &registry{dir: dir, stale: make(map[string]*compiledPolicy)}
	catalog := emptyCatalog()
	paths, err := filepath.Glob(filepath.Join(dir, "*.json"))
	if err != nil {
		return nil, err
	}
	// The active marker is published only after its complete manifest.
	marker, err := os.ReadFile(filepath.Join(dir, "current"))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	active := strings.TrimSpace(string(marker))
	var activeManifest manifest
	for _, path := range paths {
		data, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		key := digest(data)
		if filepath.Base(path) != key+".json" {
			return nil, fmt.Errorf("invalid saved manifest %s", path)
		}
		m, err := decodeManifest(data)
		if err != nil {
			return nil, err
		}
		catalog, err = catalog.add(m)
		if err != nil {
			return nil, err
		}
		if active == key {
			activeManifest = m
		}
	}
	if active != "" && activeManifest.Policies == nil {
		return nil, errors.New("missing active Coraza manifest")
	}
	// Garbage collection can remove the files of a gateway that stopped. Its
	// next start loads a manifest of its own.
	if err := catalog.warm(activeManifest, emptyCatalog()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	r.snapshot.Store(catalog)
	return r, nil
}

func writeAtomic(path string, data []byte) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".load-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err := os.Rename(f.Name(), path); err != nil {
		return err
	}
	// The active marker must never survive a power loss without its manifest.
	return syncDirectory(filepath.Dir(path))
}

func syncDirectory(path string) error {
	dir, err := os.Open(path)
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

func (r *registry) load(data []byte, replace bool) error {
	m, err := decodeManifest(data)
	if err != nil {
		return err
	}
	r.loadMu.Lock()
	defer r.loadMu.Unlock()
	previous := r.snapshot.Load()
	next, err := previous.add(m)
	if err != nil {
		return err
	}
	if replace {
		next, err = emptyCatalog().add(m)
		if err != nil {
			return err
		}
	}
	if err := next.warm(m, previous); err != nil {
		return err
	}
	key := digest(data)
	path := filepath.Join(r.dir, key+".json")
	if err := writeAtomic(path, data); err != nil {
		return err
	}
	if err := writeAtomic(filepath.Join(r.dir, "current"), []byte(key+"\n")); err != nil {
		return err
	}
	r.snapshot.Store(next)
	if replace {
		// The gateway calls replace only when all previous listeners stopped.
		// A crash during cleanup can only retain extra, validated manifests.
		paths, err := filepath.Glob(filepath.Join(r.dir, "*.json"))
		if err != nil {
			return err
		}
		for _, old := range paths {
			if old != path {
				if err := os.Remove(old); err != nil {
					return err
				}
			}
		}
		r.staleMu.Lock()
		clear(r.stale)
		r.order = nil
		r.staleMu.Unlock()
		return r.retireEngines()
	}
	return nil
}

// The privileged gateway supervisor uses the private Unix socket to await
// successful compilation and persistence before publishing new routing.
type controlRequest struct {
	Manifest json.RawMessage `json:"manifest,omitempty"`
	// All previous listeners of the gateway have stopped.
	Replace bool `json:"replace,omitempty"`
	// The gateway has applied the configuration for the loaded manifest.
	Applied bool `json:"applied,omitempty"`
	// How long its connections can still use the one before.
	Draining time.Duration `json:"draining,omitempty"`
}

type controlResponse struct {
	Error string `json:"error"`
}

var parent = os.Getppid()

func (r *registry) handleControl(conn net.Conn) {
	defer conn.Close()
	var req controlRequest
	err := json.NewDecoder(conn).Decode(&req)
	if err == nil && !req.Applied {
		err = r.load(req.Manifest, req.Replace)
		// systemd starts the next processor once this one's parent has ended. It
		// can have read the saved policies before these were among them.
		if err == nil && os.Getppid() != parent {
			err = errors.New("another Coraza processor took over while this one loaded the policies")
		}
	}
	if err == nil && (req.Applied || req.Replace) {
		err = r.applied(req.Draining)
	}
	var result controlResponse
	if err != nil {
		result.Error = err.Error()
	}
	_ = json.NewEncoder(conn).Encode(result)
}

func loadFile(socket, path string, replace bool) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return ask(socket, controlRequest{Manifest: data, Replace: replace})
}

func ask(socket string, request controlRequest) error {
	conn, err := net.Dial("unix", socket)
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := json.NewEncoder(conn).Encode(request); err != nil {
		return err
	}
	var result controlResponse
	if err := json.NewDecoder(conn).Decode(&result); err != nil {
		return err
	}
	if result.Error != "" {
		return errors.New(result.Error)
	}
	return nil
}
