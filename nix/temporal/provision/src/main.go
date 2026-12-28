package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
	"time"

	op "go.temporal.io/api/operatorservice/v1"
	wf "go.temporal.io/api/workflowservice/v1"
	"golang.org/x/time/rate"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"
)

type settings struct {
	Declaration, Host, Metrics, Lease string
	Port, Interval                    int
	Check                             []string
	TLS                               *struct {
		ServerName, CertFile, KeyFile string
		RootCaFiles                   []string
	}
}

type controller struct {
	settings
	namespaces                        map[string]namespace
	workflows                         wf.WorkflowServiceClient
	operator                          op.OperatorServiceClient
	authorized                        func() bool
	limiter                           *rate.Limiter
	passes, requests, writes, success int64
}

func readJSON(path string, dest any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, dest)
}

func (s settings) transport() (credentials.TransportCredentials, error) {
	if s.TLS == nil {
		return insecure.NewCredentials(), nil
	}
	cfg := &tls.Config{ServerName: s.TLS.ServerName}
	if len(s.TLS.RootCaFiles) != 0 {
		cfg.RootCAs = x509.NewCertPool()
		for _, path := range s.TLS.RootCaFiles {
			pem, err := os.ReadFile(path)
			if err != nil {
				return nil, err
			}
			if !cfg.RootCAs.AppendCertsFromPEM(pem) {
				return nil, fmt.Errorf("no certificates in %s", path)
			}
		}
	}
	if s.TLS.CertFile != "" {
		pair, err := tls.LoadX509KeyPair(s.TLS.CertFile, s.TLS.KeyFile)
		if err != nil {
			return nil, err
		}
		cfg.Certificates = []tls.Certificate{pair}
	}
	return credentials.NewTLS(cfg), nil
}

func (s settings) holdsLease() bool {
	var lease struct {
		Version int
		Held    bool
		Until   int64
	}
	return readJSON(s.Lease, &lease) == nil && lease.Version == 1 && lease.Held && time.Now().Unix() < lease.Until
}

// Run the mesh checker once per pass. Reuse its answer only while both
// generations are unchanged, the shared value is fresh and the lease holds.
func (s settings) writer() func() bool {
	if s.Lease == "" {
		return func() bool { return true }
	}
	if !s.holdsLease() {
		return nil
	}
	snapshot := func(path string) func() bool {
		initial, err := os.ReadFile(path)
		return func() bool {
			now, readErr := os.ReadFile(path)
			return err == nil && readErr == nil && bytes.Equal(initial, now)
		}
	}
	current, own := snapshot(s.Check[3]), snapshot(s.Check[4])
	if err := exec.Command(s.Check[0], s.Check[1:]...).Run(); err != nil {
		return nil
	}
	marker := filepath.Join(filepath.Dir(s.Check[3]), "..", ".fresh.json")
	fresh := func() bool {
		var stamp struct{ Version int }
		return readJSON(marker, &stamp) == nil && stamp.Version == 1
	}
	return func() bool {
		return fresh() && current() && own() && fresh() && s.holdsLease()
	}
}

func (c *controller) invoke(ctx context.Context, method string, req, resp any, conn *grpc.ClientConn, call grpc.UnaryInvoker, opts ...grpc.CallOption) error {
	switch req.(type) {
	case *wf.ListNamespacesRequest, *op.ListSearchAttributesRequest:
	default:
		if err := c.limiter.Wait(ctx); err != nil {
			return err
		}
		if !c.authorized() {
			return status.Errorf(codes.Aborted, "lost Temporal declaration or lease before %s", method)
		}
		c.writes++
	}
	c.requests++
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	return call(ctx, method, req, resp, conn, opts...)
}

func (c *controller) report(failed int, elapsed time.Duration) {
	if c.Metrics == "" {
		return
	}
	var cpu int64
	for _, who := range []int{syscall.RUSAGE_SELF, syscall.RUSAGE_CHILDREN} {
		var usage syscall.Rusage
		if syscall.Getrusage(who, &usage) == nil {
			cpu += usage.Utime.Nano() + usage.Stime.Nano()
		}
	}
	var buf bytes.Buffer
	row := func(key string, value any) {
		fmt.Fprintf(&buf, "idr_temporal_provision_%s %v\n", key, value)
	}
	row("reconciliations_total", c.passes)
	row("namespaces", len(c.namespaces))
	row("requests_total", c.requests)
	row("writes_total", c.writes)
	row("failed", failed)
	row("duration_seconds", elapsed.Seconds())
	row("last_success_timestamp_seconds", c.success)
	row("cpu_seconds_total", float64(cpu)/1e9)
	tmp := c.Metrics + ".tmp"
	if err := os.WriteFile(tmp, buf.Bytes(), 0644); err != nil {
		log.Print(err)
	} else if err := os.Rename(tmp, c.Metrics); err != nil {
		log.Print(err)
	}
}

func (c *controller) run() {
	var previous string
	backoff := 5
	for {
		c.authorized = c.writer()
		if c.authorized == nil {
			if previous != "" {
				previous = ""
				c.report(0, 0)
			}
			time.Sleep(2 * time.Second)
			continue
		}
		start := time.Now()
		c.passes++
		failed, delay, message := 0, c.Interval, "Temporal namespaces reconciled"
		if err := c.reconcile(context.Background()); err != nil {
			failed, delay, message = 1, min(backoff, c.Interval), err.Error()
			backoff = min(backoff*2, c.Interval)
		} else {
			backoff = 5
			c.success = time.Now().Unix()
		}
		if previous != message {
			log.Print(message)
			previous = message
		}
		c.report(failed, time.Since(start))
		time.Sleep(time.Duration(delay) * time.Second)
	}
}

func main() {
	if len(os.Args) == 3 && os.Args[1] == "--check" {
		if _, err := loadNamespaces(os.Args[2]); err != nil {
			log.Fatal(err)
		}
		return
	}
	if len(os.Args) != 2 {
		log.Fatal("usage: idr-temporal-provision SETTINGS | --check DECLARATION")
	}
	var c controller
	if err := readJSON(os.Args[1], &c.settings); err != nil {
		log.Fatal(err)
	}
	if c.Lease == "" && len(c.Check) > 0 || c.Lease != "" && (len(c.Check) != 5 || c.Check[1] != "check" || c.Check[2] != c.Declaration) {
		log.Fatal("invalid Temporal mesh authority")
	}
	namespaces, err := loadNamespaces(c.Declaration)
	if err != nil {
		log.Fatal(err)
	}
	c.namespaces = namespaces
	addr := net.JoinHostPort(c.Host, strconv.Itoa(c.Port))
	auth, err := c.transport()
	if err != nil {
		log.Fatal(err)
	}
	conn, err := grpc.NewClient(addr, grpc.WithTransportCredentials(auth), grpc.WithNoProxy(), grpc.WithUnaryInterceptor(c.invoke))
	if err != nil {
		log.Fatal(err)
	}
	defer conn.Close()
	c.workflows, c.operator = wf.NewWorkflowServiceClient(conn), op.NewOperatorServiceClient(conn)
	// Namespace replication has a separate default budget of 20 requests/s.
	// Leave capacity for workers and operator actions during bulk creation.
	c.limiter = rate.NewLimiter(10, 8)
	c.run()
}
