package main

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	reg "k8s.io/kubernetes/pkg/idrenrollment"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		log.Fatal(err)
	}
}

func run(args []string) error {
	ctx := context.Background()
	if len(args) >= 2 {
		switch args[0] {
		case "retire":
			if len(args) != 4 || args[2] == "" || !reg.Canonical(args[3]) {
				return errors.New("expected retire SETTINGS KUBECONFIG NODE")
			}
			var r registrar
			if err := readJSON(args[1], &r); err != nil {
				return err
			}
			r.Kubeconfig = args[2]
			s, err := r.connect()
			if err != nil {
				return err
			}
			return s.retireOffline(ctx, args[3])
		case "validate", "serve":
			var r registrar
			if err := readJSON(args[1], &r); err != nil {
				return err
			}
			if args[0] == "validate" {
				_, err := r.poolPrefix()
				return err
			}
			return r.serve()
		case "binding":
			var a authority
			if err := readJSON(args[1], &a); err != nil {
				return err
			}
			if len(args) == 3 {
				return a.lookup(ctx, args[2])
			}
		case "prepare", "renew", "rotate", "sign":
			var c client
			if err := readJSON(args[1], &c); err != nil {
				return err
			}
			if args[0] == "sign" {
				owner, err := c.owner("", false)
				if err != nil {
					return err
				}
				challenge, err := io.ReadAll(io.LimitReader(os.Stdin, 65537))
				if err != nil || len(challenge) == 0 || len(challenge) > 65536 {
					return errors.New("invalid drain challenge")
				}
				signature := ed25519.Sign(ed25519.NewKeyFromSeed(owner.Seed), append([]byte("idr-kubernetes-drain-v1\x00"), challenge...))
				fmt.Println(base64.StdEncoding.EncodeToString(signature))
				return nil
			}
			if args[0] == "prepare" {
				return c.prepare(ctx, args[2:])
			}
			if args[0] == "rotate" {
				_, err := c.refresh(ctx, true)
				return err
			}
			// A reload can install a much shorter-lived certificate.
			wake := make(chan os.Signal, 1)
			signal.Notify(wake, syscall.SIGHUP)
			failures := 0
			for {
				next, err := c.refresh(ctx, false)
				retired := errors.Is(err, reg.ErrRetired)
				if err != nil {
					failures++
					log.Printf("renewal: %v", err)
					next = 10 * time.Second
					if errors.Is(err, untrusted) {
						next = time.Minute
					}
					if retired {
						next = time.Hour
					}
				}
				c.report(failures, retired)
				// Credentials expire by the wall clock. It runs ahead of a
				// timer when a suspended machine resumes.
				due := time.Now().Round(0).Add(max(5*time.Second, next))
				for waiting := true; waiting; {
					select {
					case <-time.After(min(time.Minute, time.Until(due))):
						waiting = time.Until(due) > 0 && (err != nil || c.servingBacked())
					case <-wake:
						waiting = false
					}
				}
			}
		}
	}
	return errors.New("expected prepare, renew, rotate, serve, validate, retire, sign or binding")
}

func readJSON(path string, v any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, v)
}

func output(v any) error { return json.NewEncoder(os.Stdout).Encode(v) }

// A credential replacement must be durable before a consumer or the
// registrar can begin relying on it. Keep the enclosing directory stable.
func publish(path string, data []byte) error {
	return publishFor(path, data, -1, 0700)
}

// With a group ID other than -1 the group may read the file.
func publishFor(path string, data []byte, gid int, dirMode os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	fileMode := os.FileMode(0600)
	if gid >= 0 {
		fileMode = 0640
		if err := os.Lchown(dir, 0, gid); err != nil {
			return err
		}
	}
	if err := os.Chmod(dir, dirMode); err != nil {
		return err
	}
	// Cilium sees the entire agent directory. Never expose staging files
	// there, even if the writer crashes before the rename.
	stage := dir
	if filepath.Base(dir) == "agent" {
		stage = filepath.Dir(dir)
	}
	f, err := os.CreateTemp(stage, ".pending-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if gid >= 0 {
		if err = f.Chown(0, gid); err == nil {
			err = f.Chmod(fileMode)
		}
	}
	if err == nil {
		if _, err = f.Write(data); err == nil {
			err = f.Sync()
		}
	}
	closed := f.Close()
	if err != nil {
		return err
	}
	if closed != nil {
		return closed
	}
	if err = os.Rename(f.Name(), path); err != nil {
		return err
	}
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}
