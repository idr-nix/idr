package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/TwiN/gatus/v5/config"
	"github.com/TwiN/gatus/v5/storage"
	_ "github.com/TwiN/gatus/v5/storage/store/sql"
	"github.com/TwiN/logr"
)

type monitor struct{ kind, key string }

type inventory map[monitor]bool

// initializeStorage in Gatus removes every other endpoint and suite on
// startup and reload, including their results by cascading foreign keys.
func monitors(c *config.Config) inventory {
	keys := inventory{}
	for _, ep := range c.Endpoints {
		keys[monitor{"endpoint", ep.Key()}] = true
	}
	for _, ep := range c.ExternalEndpoints {
		keys[monitor{"endpoint", ep.Key()}] = true
	}
	for _, suite := range c.Suites {
		keys[monitor{"suite", suite.Key()}] = true
		for _, ep := range suite.Endpoints {
			keys[monitor{"endpoint", ep.Key()}] = true
		}
	}
	return keys
}

func (keys inventory) require(m monitor) error {
	if !keys[m] {
		return fmt.Errorf("would purge %s history for key %q. Keep the same group and name with enabled = false to pause monitoring", m.kind, m.key)
	}
	return nil
}

func (keys inventory) checkDatabase(store *storage.Config) error {
	probe := "SELECT to_regclass('endpoints') IS NOT NULL, to_regclass('suites') IS NOT NULL"
	if store.Type == storage.TypeSQLite {
		probe = "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE name = 'endpoints'), EXISTS(SELECT 1 FROM sqlite_schema WHERE name = 'suites')"
	}
	// Driver diagnostics can contain the connection string.
	errInventory := errors.New("cannot read Gatus history. Check database connectivity, permissions and schema")
	db, err := sql.Open(string(store.Type), store.Path)
	if err != nil {
		return errInventory
	}
	defer db.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	var endpoints, suites bool
	if err := db.QueryRowContext(ctx, probe).Scan(&endpoints, &suites); err != nil || endpoints != suites {
		return errInventory
	}
	if !endpoints {
		return nil // Gatus creates both tables at first start.
	}
	rows, err := db.QueryContext(ctx, "SELECT 'endpoint', endpoint_key FROM endpoints UNION ALL SELECT 'suite', suite_key FROM suites")
	if err != nil {
		return errInventory
	}
	defer rows.Close()
	for rows.Next() {
		var m monitor
		if err := rows.Scan(&m.kind, &m.key); err != nil {
			return errInventory
		}
		if err := keys.require(m); err != nil {
			return err
		}
	}
	if rows.Err() != nil {
		return errInventory
	}
	return nil
}

func load(path string) (*config.Config, error) {
	// Refuse the fallback to a default file in a different directory.
	if info, err := os.Stat(path); err != nil || !info.Mode().IsRegular() {
		return nil, errors.New("expected one Gatus configuration file")
	}
	return config.LoadConfiguration(path)
}

func run(args []string) error {
	if len(args) == 2 && args[0] == "--check" {
		_, err := load(args[1])
		return err
	}
	if len(args) < 1 || len(args) > 2 {
		return errors.New("expected a candidate and optionally the running configuration")
	}
	c, err := load(args[0])
	if err != nil {
		return errors.New("invalid rendered Gatus configuration")
	}
	if c.Storage.Type == storage.TypeMemory {
		return nil
	}
	keys := monitors(c)
	if len(args) == 2 {
		// A probe can still write its first result between this preflight
		// and the running process noticing its replacement configuration.
		prev, err := load(args[1])
		if err != nil {
			return errors.New("cannot read running Gatus configuration")
		}
		for m := range monitors(prev) {
			if err := keys.require(m); err != nil {
				return err
			}
		}
	}
	return keys.checkDatabase(c.Storage)
}

func main() {
	logr.SetOutput(io.Discard)
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "idr-gatus-guard:", err)
		os.Exit(1)
	}
}
