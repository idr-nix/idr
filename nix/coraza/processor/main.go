package main

import (
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"math"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	ext "github.com/envoyproxy/go-control-plane/envoy/service/ext_proc/v3"
	"google.golang.org/grpc"
)

func check(path string) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	m, err := decodeManifest(data)
	if err != nil {
		return err
	}
	c, err := emptyCatalog().add(m)
	if err != nil {
		return err
	}
	return c.warm(m, emptyCatalog())
}

func serve(directory, socket, engine string) error {
	calls, err := takeOver()
	if err != nil {
		return err
	}
	if err := useTemporaryDirectory(filepath.Join(directory, "tmp")); err != nil {
		return err
	}
	r, err := openEngineRegistry(directory, engine)
	if err != nil {
		return err
	}
	r.applied = calls.applied
	if entry, err := os.Lstat(socket); err == nil && entry.Mode()&os.ModeSocket != 0 {
		// A forced termination can leave a stale Unix socket on disk.
		if conn, err := net.Dial("unix", socket); err == nil {
			conn.Close()
			return errors.New("Coraza control socket is already active")
		}
		if err := os.Remove(socket); err != nil {
			return err
		}
	}
	control, err := net.Listen("unix", socket)
	if err != nil {
		return err
	}
	// The next process can already have its own socket at this path.
	control.(*net.UnixListener).SetUnlinkOnClose(false)
	defer control.Close()
	if err := os.Chmod(socket, 0600); err != nil {
		return err
	}
	// The gateway's own buffer limit bounds each message: Envoy's
	// per_connection_buffer_limit_bytes and agentgateway's maxBufferSize.
	server := grpc.NewServer(grpc.MaxRecvMsgSize(math.MaxInt32))
	ext.RegisterExternalProcessorServer(server, &processor{registry: r})
	defer server.Stop()
	failed := make(chan error, 2)
	go func() { failed <- calls.serve(server) }()
	go func() {
		for {
			conn, err := control.Accept()
			if err != nil {
				failed <- err
				return
			}
			go r.handleControl(conn)
		}
	}()
	stopping := make(chan os.Signal, 1)
	signal.Notify(stopping, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(stopping)
	if err := calls.ready(); err != nil {
		return err
	}
	select {
	case err := <-failed:
		return err
	case <-stopping:
		// The signal can come again, once for each thread of the parent.
		control.Close()
		calls.leave()
		<-calls.relieved
		// The streams end with the gateway's requests, or with the gateway.
		server.GracefulStop()
		return nil
	}
}

func run(args []string) error {
	usage := errors.New("usage: idr-coraza check MANIFEST | serve --registry DIR [--engine DIGEST] [--control SOCKET] --listen ADDR | load [--replace] (--control SOCKET | --registry DIR) MANIFEST | applied [--draining DURATION] --control SOCKET")
	if len(args) == 0 {
		return usage
	}
	switch args[0] {
	case "check":
		if len(args) != 2 {
			return usage
		}
		return check(args[1])
	// The first runs the second, with the same arguments, as a child.
	case "serve", "work":
		flags := flag.NewFlagSet("serve", flag.ContinueOnError)
		dir := flags.String("registry", "", "private runtime directory")
		engine := flags.String("engine", "", "digest of the processor handling this gateway's saved policies")
		socket := flags.String("control", "", "private supervisor socket (default DIR/control)")
		listen := flags.String("listen", "", "loopback address and port")
		if err := flags.Parse(args[1:]); err != nil {
			return err
		}
		if *dir == "" || *listen == "" || flags.NArg() != 0 {
			return usage
		}
		if *socket == "" {
			*socket = filepath.Join(*dir, "control")
		}
		if args[0] == "serve" {
			endpoint, err := netip.ParseAddrPort(*listen)
			if err != nil || !endpoint.Addr().IsLoopback() {
				return errors.New("Coraza must listen on an IP address on loopback")
			}
			return supervise(endpoint.String(), args[1:])
		}
		return serve(*dir, *socket, *engine)
	case "load":
		flags := flag.NewFlagSet("load", flag.ContinueOnError)
		dir := flags.String("registry", "", "private runtime directory")
		socket := flags.String("control", "", "private supervisor socket (default DIR/control)")
		replace := flags.Bool("replace", false, "drop retired revisions on a full gateway start")
		if err := flags.Parse(args[1:]); err != nil {
			return err
		}
		if (*socket == "" && *dir == "") || flags.NArg() != 1 {
			return usage
		}
		if *socket == "" {
			*socket = filepath.Join(*dir, "control")
		}
		return loadFile(*socket, flags.Arg(0), *replace)
	case "applied":
		flags := flag.NewFlagSet("applied", flag.ContinueOnError)
		socket := flags.String("control", "", "private supervisor socket")
		draining := flags.Duration("draining", 0, "how long connections of the gateway can use its earlier configuration")
		if err := flags.Parse(args[1:]); err != nil {
			return err
		}
		if *socket == "" || flags.NArg() != 0 {
			return usage
		}
		return ask(*socket, controlRequest{Applied: true, Draining: *draining})
	default:
		return usage
	}
}

func main() {
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stderr, nil)))
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
