// Goose exposes session locking through its provider API. The CLI can also
// quote the entire connection string on an open error, including credentials.
package main

import (
	"context"
	"database/sql"
	"errors"
	"flag"
	"fmt"
	"log"
	"log/slog"
	"math/rand/v2"
	"net"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/go-sql-driver/mysql"
	"github.com/pressly/goose/v3"
	"github.com/pressly/goose/v3/lock"
)

// Goose's YDB driver reports the build version.
var version string

func versionFromBuildInfo() string { return version }

func credential(name string) string {
	data, err := os.ReadFile(filepath.Join(os.Getenv("CREDENTIALS_DIRECTORY"), name))
	if err != nil {
		log.Fatal(err)
	}
	return strings.TrimSuffix(string(data), "\n")
}

func connectionString(driver string, withPassword bool) string {
	dsn, public := os.LookupEnv("GOOSE_DBSTRING")
	if !public {
		dsn = credential("dbstring")
	}
	switch driver {
	case "mysql", "tidb", "starrocks":
		cfg, err := mysql.ParseDSN(dsn)
		if err != nil {
			log.Fatal("invalid MySQL connection string")
		}
		if withPassword {
			if cfg.User == "" || cfg.Passwd != "" {
				log.Fatal("expected a MySQL user without a password")
			}
			cfg.Passwd = credential("password")
		}
		cfg.ParseTime = true // Goose scans version timestamps into time.Time.
		return cfg.FormatDSN()
	}
	if !withPassword {
		return dsn
	}
	u, err := url.Parse(dsn)
	if err != nil || u.User == nil || u.User.Username() == "" {
		log.Fatal("expected a connection URL with a user name")
	}
	u.User = url.UserPassword(u.User.Username(), credential("password"))
	return u.String()
}

// The proxy can listen before PostgreSQL has a primary, a role or a
// database. Retry only the initial connection, never a migration.
func waitAvailable(ctx context.Context, db *sql.DB, timeout time.Duration) {
	ctx, cancelWait := context.WithTimeout(ctx, timeout)
	defer cancelWait()
	start := time.Now()
	// Some drivers can block in the initial handshake past PingContext's
	// deadline. Disarm the process deadline before running any SQL.
	stopTimeout := context.AfterFunc(ctx, func() {
		log.Fatalf("database unavailable after %v: %v", time.Since(start), ctx.Err())
	})
	delay := 250 * time.Millisecond
	for attempt := 1; ; attempt++ {
		probe, cancel := context.WithTimeout(ctx, 10*time.Second)
		err := db.PingContext(probe)
		cancel()
		if err == nil {
			if !stopTimeout() {
				log.Fatal(ctx.Err())
			}
			slog.Info("database ready", "attempts", attempt, "duration", time.Since(start))
			return
		}
		// Driver errors can quote the connection string. Keep the category
		// and the server's error code without repeating its message.
		cause := fmt.Sprintf("%T", err)
		var state interface{ SQLState() string }
		var server interface{ SQLErrorNumber() int32 }
		var my *mysql.MySQLError
		var dns *net.DNSError
		switch {
		case errors.As(err, &state):
			cause = "SQLSTATE " + state.SQLState()
		case errors.As(err, &server):
			cause = fmt.Sprintf("SQL Server %d", server.SQLErrorNumber())
		case errors.As(err, &my):
			cause = fmt.Sprintf("MySQL %d", my.Number)
		case errors.As(err, &dns):
			cause = "DNS lookup failed"
		case errors.Is(err, syscall.ECONNREFUSED):
			cause = "connection refused"
		case errors.Is(err, context.DeadlineExceeded):
			cause = "connection timed out"
		}
		wait := delay/2 + rand.N(delay/2)
		slog.Warn("connection failed", "attempt", attempt, "cause", cause, "retry_in", wait)
		time.Sleep(wait)
		delay = min(delay*2, 10*time.Second)
	}
}

func main() {
	started := time.Now()
	connectTimeout := flag.Duration("connect-timeout", 5*time.Minute, "maximum initial connection wait")
	lockTimeout := flag.Uint64("lock-timeout", 0, "migration lock wait in seconds, 0 disables locking")
	allowMissing := flag.Bool("allow-missing", false, "apply missing out-of-order migrations")
	withPassword := flag.Bool("password", false, "read the password credential")
	flag.Parse()

	driver := os.Getenv("GOOSE_DRIVER")
	dialect := goose.Dialect(driver)
	switch driver {
	case "pgx":
		dialect = goose.DialectPostgres
	case "sqlite":
		dialect = goose.DialectSQLite3
	case "sqlserver", "azuresql":
		dialect = goose.DialectMSSQL
	}
	db, err := goose.OpenDBWithDriver(driver, connectionString(driver, *withPassword))
	if err != nil {
		log.Fatalf("cannot open %q database, check driver and connection string", driver)
	}
	defer db.Close()

	options := []goose.ProviderOption{
		goose.WithTableName(os.Getenv("GOOSE_TABLE")),
		goose.WithAllowOutofOrder(*allowMissing),
	}
	if *lockTimeout > 0 {
		switch dialect {
		case goose.DialectPostgres:
			locker, err := lock.NewPostgresSessionLocker(lock.WithLockTimeout(1, *lockTimeout))
			if err != nil {
				log.Fatal(err)
			}
			options = append(options, goose.WithSessionLocker(locker))
		case goose.DialectMySQL:
			locker, err := lock.NewMySQLTableLocker(lock.WithTableLockTimeout(time.Second, *lockTimeout))
			if err != nil {
				log.Fatal(err)
			}
			options = append(options, goose.WithLocker(locker))
		default:
			log.Fatalf("no migration lock for %q", driver)
		}
	}
	provider, err := goose.NewProvider(dialect, db, os.DirFS(os.Getenv("GOOSE_MIGRATION_DIR")), options...)
	if err != nil {
		log.Fatal(err)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	waitAvailable(ctx, db, *connectTimeout)
	start := time.Now()
	results, err := provider.Up(ctx)
	var partial *goose.PartialError
	if errors.As(err, &partial) {
		results = partial.Applied
	}
	var sqlTime time.Duration
	for _, result := range results {
		sqlTime += result.Duration
		slog.Info("applied", "file", result.Source.Path, "duration", result.Duration)
	}
	var usage syscall.Rusage
	if syscall.Getrusage(syscall.RUSAGE_SELF, &usage) == nil {
		slog.Info("goose run", "applied", len(results), "success", err == nil,
			"elapsed_seconds", time.Since(started).Seconds(), "migration_seconds", time.Since(start).Seconds(),
			"applied_seconds", sqlTime.Seconds(), "cpu_seconds", float64(usage.Utime.Nano()+usage.Stime.Nano())/1e9,
			"peak_kib", usage.Maxrss)
	}
	if err != nil {
		log.Fatal(err)
	}
}
