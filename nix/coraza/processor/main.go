package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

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

func notifyReady() error {
	socket := os.Getenv("NOTIFY_SOCKET")
	if socket == "" {
		return nil
	}
	conn, err := net.Dial("unixgram", socket)
	if err != nil {
		return err
	}
	defer conn.Close()
	_, err = io.WriteString(conn, "READY=1")
	return err
}

func serve(address, directory, socket, engine string) error {
	endpoint, err := netip.ParseAddrPort(address)
	if err != nil || !endpoint.Addr().IsLoopback() {
		return errors.New("Coraza must listen on an IP address on loopback")
	}
	r, err := openEngineRegistry(directory, engine)
	if err != nil {
		return err
	}
	data, err := net.Listen("tcp", address)
	if err != nil {
		return err
	}
	defer data.Close()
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
	defer control.Close()
	if err := os.Chmod(socket, 0600); err != nil {
		return err
	}
	// Agentgateway's default LLM buffer can carry 32 MiB in one gRPC message.
	// Allow its protobuf envelope as well. Each WAF consumes at most 1 MiB.
	server := grpc.NewServer(grpc.MaxRecvMsgSize(33 << 20))
	ext.RegisterExternalProcessorServer(server, &processor{registry: r})
	defer server.Stop()
	failed := make(chan error, 2)
	go func() { failed <- server.Serve(data) }()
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
	if err := notifyReady(); err != nil {
		return err
	}
	select {
	case err := <-failed:
		return err
	case <-stopping:
		done := make(chan struct{})
		go func() {
			server.GracefulStop()
			close(done)
		}()
		select {
		case <-done:
		case <-time.After(10 * time.Second):
			server.Stop()
			<-done
		}
		return nil
	}
}

func run(args []string) error {
	usage := errors.New("usage: idr-coraza check MANIFEST | serve --registry DIR [--engine DIGEST] [--control SOCKET] --listen ADDR | load [--replace] (--control SOCKET | --registry DIR) MANIFEST")
	if len(args) == 0 {
		return usage
	}
	switch args[0] {
	case "check":
		if len(args) != 2 {
			return usage
		}
		return check(args[1])
	case "serve":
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
		return serve(*listen, *dir, *socket, *engine)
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
