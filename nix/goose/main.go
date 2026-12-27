// Goose exposes session locking through its provider API. The CLI can also
// quote the entire connection string on an open error, including credentials.
package main

import (
	"context"
	"database/sql"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"log"
	"log/slog"
	"math/rand/v2"
	"net"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/go-sql-driver/mysql"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/pressly/goose/v3"
	"github.com/pressly/goose/v3/internal/sqlparser"
	"github.com/pressly/goose/v3/lock"
)

// systemd restarts the migrator after any other failure. The service module
// names this status in RestartPreventExitStatus.
const migrationFailed = 65 // EX_DATAERR

const probeTimeout = 10 * time.Second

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

// Driver errors can quote the connection string. Keep the category and the
// server's error code without repeating its message.
func cause(err error) string {
	var state interface{ SQLState() string }
	var server interface{ SQLErrorNumber() int32 }
	var my *mysql.MySQLError
	var dns *net.DNSError
	switch {
	case errors.As(err, &state):
		return "SQLSTATE " + state.SQLState()
	case errors.As(err, &server):
		return fmt.Sprintf("SQL Server %d", server.SQLErrorNumber())
	case errors.As(err, &my):
		return fmt.Sprintf("MySQL %d", my.Number)
	case errors.As(err, &dns):
		return "DNS lookup failed"
	case errors.Is(err, syscall.ECONNREFUSED):
		return "connection refused"
	case errors.Is(err, context.DeadlineExceeded):
		return "connection timed out"
	case errors.Is(err, io.ErrUnexpectedEOF), errors.Is(err, syscall.ECONNRESET):
		return "connection lost"
	}
	return fmt.Sprintf("%T", err)
}

// systemd counts its automatic restarts from the last start that a boot, a
// deployment or an operator asked for.
func restarted(unit string) bool {
	count, err := exec.Command("systemctl", "show", "--property=NRestarts", "--value", unit).Output()
	return err == nil && strings.TrimSpace(string(count)) != "0"
}

func backoff(delay *time.Duration) time.Duration {
	wait := *delay/2 + rand.N(*delay/2)
	*delay = min(*delay*2, 10*time.Second)
	return wait
}

// The proxy can listen before PostgreSQL has a primary, a role or a
// database, so any error is worth another attempt until the timeout.
func connect(ctx context.Context, driver, dsn string, timeout time.Duration, once bool) *sql.DB {
	ctx, cancelWait := context.WithTimeout(ctx, timeout)
	defer cancelWait()
	start := time.Now()
	// Some drivers can block past a context's deadline: YDB's already opens
	// the database here. Disarm the process deadline before running any SQL.
	stopTimeout := context.AfterFunc(ctx, func() {
		log.Fatalf("database unavailable after %v: %v", time.Since(start), ctx.Err())
	})
	db, err := goose.OpenDBWithDriver(driver, dsn)
	if err != nil {
		log.Fatalf("cannot open %q database, check driver and connection string", driver)
	}
	delay := 250 * time.Millisecond
	for attempt := 1; ; attempt++ {
		probe, cancel := context.WithTimeout(ctx, probeTimeout)
		err := db.PingContext(probe)
		cancel()
		if err == nil {
			if !stopTimeout() {
				log.Fatal(ctx.Err())
			}
			slog.Info("database ready", "attempts", attempt, "duration", time.Since(start))
			return db
		}
		if once {
			log.Fatalf("database still unavailable: %s", cause(err))
		}
		wait := backoff(&delay)
		slog.Warn("connection failed", "attempt", attempt, "cause", cause(err), "retry_in", wait)
		time.Sleep(wait)
	}
}

// Whether PostgreSQL or YSQL undid the failed attempt for a reason outside of
// the migration: a conflict with another session or a lost connection.
func transient(migrations fs.FS, err error) bool {
	var server *pgconn.PgError
	var partial *goose.PartialError
	answered := errors.As(err, &server)
	if errors.As(err, &partial) {
		parsed, err := sqlparser.ParseAllFromFS(migrations, partial.Failed.Source.Path, false)
		if err != nil || !parsed.UseTx {
			return false
		}
		if !answered {
			return true
		}
	}
	if !answered {
		return false
	}
	switch server.Code {
	case "40001", // serialization_failure
		"40P01", // deadlock_detected
		"55P03": // lock_not_available
		return true
	case "XX000": // internal_error
		// YSQL's for a catalog that changed meanwhile, where it is not 40001.
		return strings.Contains(server.Message, "MISMATCHED_SCHEMA")
	}
	// The server ended the session, or PgBouncer did, which reports 08P01 also
	// for a server that it lost.
	return strings.HasPrefix(server.Code, "57P") || strings.HasPrefix(server.Code, "08")
}

// A provider tries to create the version table only once, and its lock counts
// its attempts, so each run needs new ones.
func migrate(ctx context.Context, db *sql.DB, dialect goose.Dialect, migrations fs.FS, lockTimeout uint64, allowMissing bool) ([]*goose.MigrationResult, error) {
	options := []goose.ProviderOption{
		goose.WithTableName(os.Getenv("GOOSE_TABLE")),
		goose.WithAllowOutofOrder(allowMissing),
	}
	if lockTimeout > 0 {
		switch dialect {
		case goose.DialectPostgres:
			locker, err := lock.NewPostgresSessionLocker(lock.WithLockTimeout(1, lockTimeout))
			if err != nil {
				return nil, err
			}
			options = append(options, goose.WithSessionLocker(locker))
		case goose.DialectMySQL:
			locker, err := lock.NewMySQLTableLocker(lock.WithTableLockTimeout(time.Second, lockTimeout))
			if err != nil {
				return nil, err
			}
			options = append(options, goose.WithLocker(locker))
		default:
			return nil, fmt.Errorf("no migration lock for %q", dialect)
		}
	}
	provider, err := goose.NewProvider(dialect, db, migrations, options...)
	if err != nil {
		return nil, err
	}
	results, err := provider.Up(ctx)
	var partial *goose.PartialError
	if errors.As(err, &partial) {
		results = partial.Applied
	}
	return results, err
}

func main() {
	started := time.Now()
	connectTimeout := flag.Duration("connect-timeout", 5*time.Minute, "maximum wait for the database, and how long conflicts are retried")
	lockTimeout := flag.Uint64("lock-timeout", 0, "migration lock wait in seconds, 0 disables locking")
	allowMissing := flag.Bool("allow-missing", false, "apply missing out-of-order migrations")
	withPassword := flag.Bool("password", false, "read the password credential")
	unit := flag.String("unit", "", "systemd unit that runs this program")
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
	dsn := connectionString(driver, *withPassword)
	migrations := os.DirFS(os.Getenv("GOOSE_MIGRATION_DIR"))
	// The start job of an automatic restart holds up multi-user.target, and so
	// every deployment. Several migrators that each wait long would take turns
	// and hold it up for ever.
	again := *unit != "" && restarted(*unit)
	if again {
		*connectTimeout = min(*connectTimeout, probeTimeout)
		*lockTimeout = min(*lockTimeout, uint64(probeTimeout/time.Second))
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	db := connect(ctx, driver, dsn, *connectTimeout, again)
	start := time.Now()
	delay := 250 * time.Millisecond
	var count int
	var sqlTime time.Duration
	var retry bool
	var err error
	for {
		var applied []*goose.MigrationResult
		applied, err = migrate(ctx, db, dialect, migrations, *lockTimeout, *allowMissing)
		db.Close()
		// connect exits when the database stays away, and no later run reports
		// these again.
		for _, result := range applied {
			count++
			sqlTime += result.Duration
			slog.Info("applied", "file", result.Source.Path, "duration", result.Duration)
		}
		retry = dialect == goose.DialectPostgres && transient(migrations, err)
		wait := backoff(&delay)
		left := *connectTimeout - time.Since(start) - wait
		if !retry || left <= 0 {
			break
		}
		slog.Warn("interrupted", "cause", cause(err), "retry_in", wait)
		time.Sleep(wait)
		db = connect(ctx, driver, dsn, left, again)
	}
	var usage syscall.Rusage
	if syscall.Getrusage(syscall.RUSAGE_SELF, &usage) == nil {
		slog.Info("goose run", "applied", count, "success", err == nil,
			"elapsed_seconds", time.Since(started).Seconds(), "migration_seconds", time.Since(start).Seconds(),
			"applied_seconds", sqlTime.Seconds(), "cpu_seconds", float64(usage.Utime.Nano()+usage.Stime.Nano())/1e9,
			"peak_kib", usage.Maxrss)
	}
	if err == nil {
		return
	}
	log.Print(err)
	var partial *goose.PartialError
	if errors.As(err, &partial) && !retry {
		os.Exit(migrationFailed)
	}
	os.Exit(1)
}
