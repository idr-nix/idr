package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"slices"
	"strings"
	"syscall"
	"time"

	api "k8s.io/api/core/v1"
	kerrors "k8s.io/apimachinery/pkg/api/errors"
	meta "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
)

// The drain controller marks the Node of a worker that it has retired.
const retiredMark = "idr.io/retired"

// Since when this registrar has seen the same Lease renewal and drain mark.
type renewal struct {
	at, since   time.Time
	mark        string
	node, lease types.UID
}

type retirement struct {
	revoked, present, stable, expired, marked, hour bool
}

// An operator can retire a lost machine with their own API privileges.
// Reuse the registrar's observations and never bypass a live Lease.
func (s *server) retireOffline(ctx context.Context, name string) error {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	for {
		if err := s.authorized(ctx); err != nil {
			return err
		}
		previous := s.renewals[name]
		done, err := s.retire(ctx, name, false)
		if err != nil || done {
			return err
		}
		if !previous.since.IsZero() && previous != s.renewals[name] {
			return errors.New("the worker's Lease or drain mark changed during retirement")
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("worker %s is not idle. A worker without a retirement mark must be offline for an hour", name)
		case <-time.After(5 * time.Second):
		}
	}
}

// Retirement is final. Each replica retires the listed workers and checks
// again every 15 seconds those that it has not finished, and whether a
// revoked worker has a Node again.
func (s *server) retirements() {
	finished := map[string]bool{}
	for {
		start := time.Now()
		pending, urgent := 0, 0
		for _, name := range slices.Concat(s.Revoked, s.Retired) {
			revoked := slices.Contains(s.Revoked, name)
			ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
			if finished[name] && (!revoked || s.absent(ctx, name)) {
				cancel()
				continue
			}
			done, err := s.retire(ctx, name, revoked)
			cancel()
			if err != nil {
				log.Printf("retirement of %s: %v", name, err)
			}
			if err != nil || done {
				delete(s.renewals, name)
			}
			if done {
				finished[name] = true
			} else {
				delete(finished, name)
				pending++
				if revoked {
					urgent++
				}
			}
		}
		s.report(pending, urgent, len(finished), time.Since(start))
		time.Sleep(15 * time.Second)
	}
}

// A stolen machine can register its Node again with a certificate that is
// still valid, until bootstrap has installed the policy that refuses it.
func (s *server) absent(ctx context.Context, name string) bool {
	_, err := s.client.Nodes().Get(ctx, name, meta.GetOptions{})
	if err != nil && !kerrors.IsNotFound(err) {
		log.Printf("check of revoked %s: %v", name, err)
	}
	return kerrors.IsNotFound(err)
}

// Whether the worker is retired, together with its Node and accounts.
func (s *server) retire(ctx context.Context, name string, revoked bool) (bool, error) {
	r := s.registry(s.client)
	if err := r.Header(ctx); err != nil {
		return false, err
	}
	w, cm, err := r.Read(ctx, name)
	if kerrors.IsNotFound(err) {
		// Also a worker that enrolled after the snapshot of a restored registry.
		// Without a record this might instead be an unrelated static Node.
		if revoked && !s.absent(ctx, name) {
			return false, errors.New("no worker record and cannot confirm the revoked Node is gone. Check its owner before deleting it")
		}
		return true, errors.New("no worker of this name has enrolled")
	}
	if err != nil {
		return false, err
	}
	node, err := s.client.Nodes().Get(ctx, name, meta.GetOptions{})
	if kerrors.IsNotFound(err) {
		node = nil
	} else if err != nil {
		return false, err
	} else if w.NodeUID != nil && node.UID != *w.NodeUID && !revoked {
		// Another object under the reserved name is not the worker's. Under
		// a revoked name it may be the stolen machine's, so it goes too.
		node = nil
	}
	if w.State != "retired" {
		facts := retirement{revoked: revoked, present: node != nil}
		if facts.present && !revoked {
			if err := s.observe(ctx, node, &facts); err != nil {
				return false, err
			}
		}
		if !mayRetire[facts] {
			return false, nil
		}
		if w.State == "active" {
			if err := r.Verify(ctx, w, cm); err != nil {
				return false, err
			}
		} else if err := pin(ctx, r, w); err != nil {
			return false, err
		}
		w.State, w.Previous = "retired", nil
		if _, err := write(ctx, r, cm, r.Node(name), "worker.json", w, false, ""); err != nil {
			return false, err
		}
		log.Printf("retired worker %s", name)
	}
	// Its tokens are bound to the Node and end with it.
	if node != nil {
		if w.NodeUID != nil && node.UID != *w.NodeUID {
			log.Printf("revoked worker %s registered a Node again", name)
		}
		err := s.client.Nodes().Delete(ctx, name, meta.DeleteOptions{Preconditions: &meta.Preconditions{UID: &node.UID}})
		if err != nil && !kerrors.IsNotFound(err) && !kerrors.IsConflict(err) {
			return false, err
		}
	}
	accounts := map[string]types.UID{s.BootstrapNamespace: w.BootstrapUID}
	if s.AgentRole != "" {
		accounts[s.AgentNamespace] = ""
	}
	for ns, uid := range accounts {
		if err := s.removeAccount(ctx, ns, name, uid); err != nil {
			return false, err
		}
	}
	return true, nil
}

func (s *server) observe(ctx context.Context, node *api.Node, facts *retirement) error {
	var uid types.UID
	renewed, duration := node.CreationTimestamp.Time, 40*time.Second
	lease, err := s.leases.Leases("kube-node-lease").Get(ctx, node.Name, meta.GetOptions{})
	if err == nil {
		uid = lease.UID
		if lease.Spec.RenewTime != nil {
			renewed = lease.Spec.RenewTime.Time
		}
		if lease.Spec.LeaseDurationSeconds != nil {
			duration = time.Duration(*lease.Spec.LeaseDurationSeconds) * time.Second
		}
	} else if !kerrors.IsNotFound(err) {
		return err
	}
	// After an outage of the API every Lease is old. Only one that stays
	// unchanged while the API answers shows that no kubelet renews it.
	mark := node.Annotations[retiredMark]
	seen, ok := s.renewals[node.Name]
	if !ok || seen.node != node.UID || seen.lease != uid || !seen.at.Equal(renewed) || seen.mark != mark {
		seen = renewal{renewed, time.Now(), mark, node.UID, uid}
		s.renewals[node.Name] = seen
	}
	if duration <= 0 {
		return errors.New("invalid worker Lease duration")
	}
	age := time.Since(renewed)
	facts.stable = time.Since(seen.since) > duration
	facts.expired = age > duration
	facts.marked = mark != ""
	facts.hour = age > time.Hour
	return nil
}

func (s *server) removeAccount(ctx context.Context, ns, name string, uid types.UID) error {
	accounts := s.client.ServiceAccounts(ns)
	account, err := accounts.Get(ctx, name, meta.GetOptions{})
	if kerrors.IsNotFound(err) {
		return nil
	}
	if err != nil {
		return err
	}
	if uid != "" && account.UID != uid {
		return nil
	}
	err = accounts.Delete(ctx, name, meta.DeleteOptions{Preconditions: &meta.Preconditions{UID: &account.UID}})
	if kerrors.IsNotFound(err) || kerrors.IsConflict(err) {
		return nil
	}
	return err
}

func (s *server) report(pending, urgent, finished int, pass time.Duration) {
	if s.Metrics == "" {
		return
	}
	var b strings.Builder
	var usage syscall.Rusage
	if syscall.Getrusage(syscall.RUSAGE_SELF, &usage) == nil {
		cpu := time.Duration(usage.Utime.Nano() + usage.Stime.Nano())
		fmt.Fprintf(&b, "# HELP idr_kubernetes_registrar_cpu_seconds_total Registrar CPU time.\n# TYPE idr_kubernetes_registrar_cpu_seconds_total counter\nidr_kubernetes_registrar_cpu_seconds_total %f\n", cpu.Seconds())
	}
	fmt.Fprintf(&b, "# HELP idr_kubernetes_registrar_revocations_pending Revoked workers whose removal is unconfirmed.\n# TYPE idr_kubernetes_registrar_revocations_pending gauge\nidr_kubernetes_registrar_revocations_pending %d\n", urgent)
	fmt.Fprintf(&b, "# HELP idr_kubernetes_registrar_retirements Listed workers by whether this registrar has retired them.\n# TYPE idr_kubernetes_registrar_retirements gauge\n")
	fmt.Fprintf(&b, "idr_kubernetes_registrar_retirements{state=\"pending\"} %d\nidr_kubernetes_registrar_retirements{state=\"retired\"} %d\n", pending, finished)
	fmt.Fprintf(&b, "# HELP idr_kubernetes_registrar_retirement_pass_seconds Duration of the last check of the listed workers.\n# TYPE idr_kubernetes_registrar_retirement_pass_seconds gauge\nidr_kubernetes_registrar_retirement_pass_seconds %f\n", pass.Seconds())
	fmt.Fprintf(&b, "# HELP idr_kubernetes_registrar_requests_total Enrollments and renewals by result.\n# TYPE idr_kubernetes_registrar_requests_total counter\n")
	fmt.Fprintf(&b, "idr_kubernetes_registrar_requests_total{result=\"issued\"} %d\nidr_kubernetes_registrar_requests_total{result=\"refused\"} %d\n", s.issued.requests.Load(), s.refused.requests.Load())
	fmt.Fprintf(&b, "# HELP idr_kubernetes_registrar_request_seconds_total Time that these requests took.\n# TYPE idr_kubernetes_registrar_request_seconds_total counter\n")
	fmt.Fprintf(&b, "idr_kubernetes_registrar_request_seconds_total{result=\"issued\"} %f\nidr_kubernetes_registrar_request_seconds_total{result=\"refused\"} %f\n", time.Duration(s.issued.nanoseconds.Load()).Seconds(), time.Duration(s.refused.nanoseconds.Load()).Seconds())
	if err := publish(s.Metrics, []byte(b.String())); err != nil {
		log.Printf("metrics: %v", err)
	}
}
