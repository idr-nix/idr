package main

import (
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

var engineID = regexp.MustCompile(`^[a-f0-9]{64}$`)

// Independent restarts of a processor restore sessions' policy definitions.
// A different executable can reject a former engine's rules or manifest
// format. Its gateway also restarts and supplies its own checked generation.
func openEngineRegistry(root, engine string) (*registry, error) {
	dir := root
	if engine != "" {
		if !engineID.MatchString(engine) {
			return nil, errors.New("engine must be a lowercase SHA-256 digest")
		}
		dir = filepath.Join(root, "engines", engine)
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	r, err := openRegistry(dir)
	if err != nil || engine == "" {
		return r, err
	}
	r.engines = filepath.Dir(dir)
	return r, r.adopt()
}

// The gateway uses the policies of the processor before this one until it has
// applied its next configuration. A policy that this engine rejects fails
// only its own calls meanwhile.
func (r *registry) adopt() error {
	paths, err := filepath.Glob(filepath.Join(r.engines, "*", "*.json"))
	if err != nil {
		return err
	}
	known := r.snapshot.Load()
	latest := modified(filepath.Join(r.dir, "current"))
	var serving manifest
	for _, path := range paths {
		dir := filepath.Dir(path)
		if dir == r.dir {
			continue
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		m, err := decodeManifest(data)
		if err == nil {
			err = known.include(m)
		}
		if err != nil {
			slog.Warn("Coraza cannot read the policies of an earlier processor", "manifest", path)
			continue
		}
		marker, err := os.ReadFile(filepath.Join(dir, "current"))
		if at := modified(filepath.Join(dir, "current")); err == nil && at.After(latest) && strings.TrimSpace(string(marker))+".json" == filepath.Base(path) {
			latest, serving = at, m
		}
	}
	for id, settings := range serving.Policies {
		if known.hot[id] != nil {
			continue
		}
		p, err := compile(settings)
		if err != nil {
			slog.Warn("Coraza cannot compile a policy of an earlier processor", "policy", id)
			continue
		}
		known.active[id], known.hot[id] = p, p
	}
	return nil
}

func modified(path string) time.Time {
	entry, err := os.Stat(path)
	if err != nil {
		return time.Time{}
	}
	return entry.ModTime()
}

func (c *catalog) include(m manifest) error {
	next, err := c.add(m)
	if err == nil {
		c.policies, c.groups, c.largestManifest = next.policies, next.groups, next.largestManifest
	}
	return err
}

// A successful cold gateway start releases the earlier engines. Only the
// hash-keyed directories in our own engines directory belong to this layout.
// Leave the original flat registry available to pre-upgrade binaries.
func (r *registry) retireEngines() error {
	if r.engines == "" {
		return nil
	}
	entries, err := os.ReadDir(r.engines)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if !entry.IsDir() || !engineID.MatchString(entry.Name()) || entry.Name() == filepath.Base(r.dir) {
			continue
		}
		dir := filepath.Join(r.engines, entry.Name())
		// A crash midway through deletion can leave whole manifest files.
		// A rollback can open the directory even if its former active
		// manifest is one of the files that has already been deleted.
		if err := os.Remove(filepath.Join(dir, "current")); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if err := syncDirectory(dir); err != nil {
			return err
		}
		if err := os.RemoveAll(dir); err != nil {
			return err
		}
	}
	return nil
}
