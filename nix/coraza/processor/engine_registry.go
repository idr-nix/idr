package main

import (
	"errors"
	"os"
	"path/filepath"
	"regexp"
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
	if err == nil && engine != "" {
		r.engines = filepath.Dir(dir)
	}
	return r, err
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
