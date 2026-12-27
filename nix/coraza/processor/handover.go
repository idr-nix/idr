package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"google.golang.org/grpc"
)

// The files that a process gets from systemd or from its parent, by name.
func inheritedFiles() (names []string, files []*os.File) {
	count, _ := strconv.Atoi(os.Getenv("LISTEN_FDS"))
	names = strings.Split(os.Getenv("LISTEN_FDNAMES"), ":")
	for i := range count {
		// A program that Coraza's @inspectFile runs would hold the pipe open,
		// whose end tells the parent that its child died.
		syscall.CloseOnExec(3 + i)
		files = append(files, os.NewFile(uintptr(3+i), names[i]))
	}
	return names, files
}

// In systemd's store, the writing end of the serving process's pipe, which the
// next process gets. The pipe ends once that one serves, or when systemd has
// stopped the service.
const servingName = "serving"

// With the network namespace, which the gateway can leave: the socket goes on
// serving the one in which it was opened.
func portName(address net.Addr) string {
	namespace, _ := os.Readlink("/proc/self/ns/net")
	return fmt.Sprintf("port-%d-%s", address.(*net.TCPAddr).Port, strings.Trim(namespace, "net:[]"))
}

// What a processor tells its parent.
const (
	tellServing = 's'
	tellApplied = 'a'
)

// Runs the processor in a child, and a new one when it dies: systemd would
// hold a restart of the service back while the gateway waits for its own.
// systemd starts the next version once this process has ended, while the
// child goes on serving.
func supervise(address string, args []string) error {
	var own, previous *os.File
	var earlier []*os.File
	names, files := inheritedFiles()
	for i, file := range files {
		if names[i] == servingName {
			previous = file
			continue
		}
		listener, err := net.FileListener(file)
		if err != nil {
			return err
		}
		at := listener.Addr()
		listener.Close()
		if names[i] != portName(at) {
			file.Close()
			if err := unstore(names[i]); err != nil {
				return err
			}
		} else if at.String() == address {
			own = file
		} else {
			earlier = append(earlier, file)
		}
	}
	if previous != nil {
		if _, err := previous.Write([]byte{0}); err != nil {
			previous.Close()
			previous = nil
		}
	}
	if previous == nil {
		// Nothing serves. Should no processor start, the sockets end with this
		// process: calls would only wait in vain.
		for i := range files {
			if err := unstore(names[i]); err != nil {
				return err
			}
		}
	}
	if own == nil {
		listener, err := net.Listen("tcp", address)
		if err != nil {
			return err
		}
		if own, err = listener.(*net.TCPListener).File(); err != nil {
			return err
		}
		listener.Close()
	}
	program, err := os.Executable()
	if err != nil {
		return err
	}
	// A child gets the signal when the thread that started it ends.
	runtime.LockOSThread()
	for {
		reading, writing, err := os.Pipe()
		if err != nil {
			return err
		}
		worker := exec.Command(program, append([]string{"work"}, args...)...)
		worker.Stdout, worker.Stderr = os.Stdout, os.Stderr
		worker.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGTERM}
		worker.ExtraFiles = append([]*os.File{writing, own}, earlier...)
		given := []string{"parent", "own"}
		for range earlier {
			given = append(given, "earlier")
		}
		if previous != nil {
			worker.ExtraFiles, given = append(worker.ExtraFiles, previous), append(given, "previous")
		}
		worker.Env = append(os.Environ(), "LISTEN_FDS="+strconv.Itoa(len(given)), "LISTEN_FDNAMES="+strings.Join(given, ":"))
		if err := worker.Start(); err != nil {
			return err
		}
		writing.Close()
		if previous != nil {
			previous.Close()
			previous = nil
		}
		served := false
		told := bufio.NewReader(reading)
		for {
			message, err := told.ReadByte()
			if err != nil {
				break
			}
			switch message {
			case tellServing:
				served = true
			case tellApplied:
				for _, file := range earlier {
					file.Close()
				}
				earlier = nil
			}
		}
		reading.Close()
		err = worker.Wait()
		if !served {
			return fmt.Errorf("the Coraza processor did not start: %w", err)
		}
		slog.Error("Coraza processor died", "reason", fmt.Sprint(err))
	}
}

func notify(state string, files ...syscall.Conn) error {
	socket := os.Getenv("NOTIFY_SOCKET")
	if socket == "" {
		return nil
	}
	sender, err := syscall.Socket(syscall.AF_UNIX, syscall.SOCK_DGRAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer syscall.Close(sender)
	var rights []byte
	for _, file := range files {
		raw, err := file.SyscallConn()
		if err != nil {
			return err
		}
		if err := raw.Control(func(fd uintptr) { rights = append(rights, syscall.UnixRights(int(fd))...) }); err != nil {
			return err
		}
	}
	return syscall.Sendmsg(sender, []byte(state), rights, &syscall.SockaddrUnix{Name: socket}, 0)
}

func store(name string, file syscall.Conn) error { return notify("FDSTORE=1\nFDNAME="+name, file) }
func unstore(name string) error                  { return notify("FDSTOREREMOVE=1\nFDNAME=" + name) }

// Takes over the gateway's calls from the process before this one, which
// serves until this one is ready. When that process died, calls wait in the
// sockets meanwhile.
type handover struct {
	parent, previous *os.File
	own              *net.TCPListener
	// After a change of the address, the gateway still calls the earlier one
	// until it has applied its configuration.
	mutex   sync.Mutex
	earlier []*net.TCPListener
	// Closed once the next process serves.
	relieved chan struct{}
}

func takeOver() (*handover, error) {
	h := &handover{relieved: make(chan struct{})}
	names, files := inheritedFiles()
	for i, file := range files {
		switch names[i] {
		case "parent":
			h.parent = file
		case "previous":
			h.previous = file
		default:
			listener, err := net.FileListener(file)
			file.Close()
			if err != nil {
				return nil, err
			}
			if names[i] == "own" {
				h.own = listener.(*net.TCPListener)
			} else {
				h.earlier = append(h.earlier, listener.(*net.TCPListener))
			}
		}
	}
	if h.own == nil || h.parent == nil {
		return nil, errors.New("only idr-coraza serve starts this command")
	}
	return h, nil
}

func (h *handover) serve(server *grpc.Server) error {
	for _, listener := range h.earlier {
		go server.Serve(listener)
	}
	return server.Serve(h.own)
}

func (h *handover) ready() error {
	reading, writing, err := os.Pipe()
	if err != nil {
		return err
	}
	if err := errors.Join(unstore(servingName), store(servingName, writing), writing.Close()); err != nil {
		return err
	}
	go func() {
		io.Copy(io.Discard, reading)
		close(h.relieved)
	}()
	for _, listener := range append([]*net.TCPListener{h.own}, h.earlier...) {
		if err := store(portName(listener.Addr()), listener); err != nil {
			return err
		}
	}
	if _, err := h.parent.Write([]byte{tellServing}); err != nil {
		return err
	}
	if err := notify("READY=1"); err != nil {
		return err
	}
	if h.previous != nil {
		return h.previous.Close()
	}
	return nil
}

// Closes the sockets that the gateway no longer calls: once its connections
// from before the change have drained.
func (h *handover) applied(draining time.Duration) error {
	if draining == 0 {
		return h.retire()
	}
	time.AfterFunc(draining, func() {
		if err := h.retire(); err != nil {
			slog.Error("Coraza could not close an earlier port", "reason", err.Error())
		}
	})
	return nil
}

func (h *handover) retire() error {
	h.mutex.Lock()
	defer h.mutex.Unlock()
	if len(h.earlier) == 0 {
		return nil
	}
	for _, listener := range h.earlier {
		if err := errors.Join(unstore(portName(listener.Addr())), listener.Close()); err != nil {
			return err
		}
	}
	h.earlier = nil
	_, err := h.parent.Write([]byte{tellApplied})
	return err
}

// Stops a pending retirement: the next process gets the sockets, and can serve
// on an address that was an earlier one here.
func (h *handover) leave() {
	h.mutex.Lock()
	defer h.mutex.Unlock()
	h.earlier = nil
}

// Coraza writes large bodies and uploads to files, and opens uploads again by
// their paths. A restart removes the service's private /tmp, although the
// earlier process still serves. Each process has a directory here instead,
// locked until it ends, and removes those that are no longer locked.
func useTemporaryDirectory(path string) error {
	if err := os.MkdirAll(path, 0700); err != nil {
		return err
	}
	left, err := filepath.Glob(filepath.Join(path, "*"))
	if err != nil {
		return err
	}
	for _, directory := range left {
		lock, err := os.Open(directory)
		if err != nil {
			return err
		}
		if syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) == nil {
			err = os.RemoveAll(directory)
		}
		if err := errors.Join(err, lock.Close()); err != nil {
			return err
		}
	}
	own, err := os.MkdirTemp(path, "")
	if err != nil {
		return err
	}
	// An os.File would be closed once nothing refers to it.
	lock, err := syscall.Open(own, syscall.O_RDONLY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	if err := syscall.Flock(lock, syscall.LOCK_EX); err != nil {
		return err
	}
	return os.Setenv("TMPDIR", own)
}
