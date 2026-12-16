package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strings"
	"time"

	api "k8s.io/api/core/v1"
	kerrors "k8s.io/apimachinery/pkg/api/errors"
	meta "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	core "k8s.io/client-go/kubernetes/typed/core/v1"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
	reg "k8s.io/kubernetes/pkg/idrenrollment"
)

type authority struct {
	Cluster, Namespace, ConfigMap, Kubeconfig string
}

type binding struct {
	Version   int       `json:"version"`
	Cluster   string    `json:"cluster"`
	NodeName  string    `json:"nodeName"`
	PublicKey []byte    `json:"publicKey"`
	NodeUID   types.UID `json:"nodeUID"`
}

var conflict = errors.New("worker name, key, address or UID conflict")

func (a authority) clientConfig() (*rest.Config, error) {
	cfg, err := clientcmd.BuildConfigFromFlags("", a.Kubeconfig)
	if err != nil {
		return nil, err
	}
	cfg.Timeout = 10 * time.Second
	cfg.QPS, cfg.Burst = 50, 100
	return cfg, nil
}

func (a authority) registry(client *core.CoreV1Client) reg.Registry {
	return reg.Registry{Maps: client.ConfigMaps(a.Namespace), Cluster: a.Cluster, ConfigMap: a.ConfigMap}
}

// Only creates and conditional updates of the observed object are allowed.
// Lost replies and conflicts are retried from a fresh authenticated request.
func write(ctx context.Context, r reg.Registry, cm *api.ConfigMap, name, field string, value any, immutable bool, intent string) (*api.ConfigMap, error) {
	data, err := json.Marshal(value)
	if err != nil {
		return nil, err
	}
	create := cm == nil
	if create {
		cm = &api.ConfigMap{ObjectMeta: meta.ObjectMeta{Name: name}, Data: map[string]string{}, Immutable: &immutable}
	}
	cm.Data[field] = string(data)
	if intent != "" {
		if cm.Annotations == nil {
			cm.Annotations = map[string]string{}
		}
		cm.Annotations["idr-reservation"] = intent
	}
	if create {
		return r.Maps.Create(ctx, cm, meta.CreateOptions{})
	}
	return r.Maps.Update(ctx, cm, meta.UpdateOptions{})
}

func (a authority) lookup(ctx context.Context, name string) error {
	cfg, err := a.clientConfig()
	if err != nil {
		return err
	}
	client, err := core.NewForConfig(cfg)
	if err != nil {
		return err
	}
	r := a.registry(client)
	w, err := r.Active(ctx, name)
	if err != nil {
		return err
	}
	if w.NodeUID == nil {
		return errors.New("worker has not registered")
	}
	return output(binding{1, a.Cluster, name, w.PublicKey, *w.NodeUID})
}

func (s *server) account(ctx context.Context, ns, name string, expected types.UID) (types.UID, error) {
	accounts := s.client.ServiceAccounts(ns)
	account, err := accounts.Get(ctx, name, meta.GetOptions{})
	if kerrors.IsNotFound(err) && expected == "" {
		mount := false
		account, err = accounts.Create(ctx, &api.ServiceAccount{
			ObjectMeta: meta.ObjectMeta{Name: name}, AutomountServiceAccountToken: &mount,
		}, meta.CreateOptions{})
	}
	if err != nil {
		return "", err
	}
	if account.DeletionTimestamp != nil || account.UID == "" || expected != "" && account.UID != expected || account.AutomountServiceAccountToken == nil || *account.AutomountServiceAccountToken {
		return "", conflict
	}
	return account.UID, nil
}

func pin(ctx context.Context, r reg.Registry, w reg.Worker) error {
	object := r.Key(w.PublicKey)
	old, _, err := r.Claim(ctx, object)
	if kerrors.IsNotFound(err) && len(w.Previous) == 0 {
		_, err = write(ctx, r, nil, object, "claim.json", w.Claim, true, "")
	} else if err == nil && !old.Matches(w.Claim) {
		return conflict
	}
	return err
}

// A previous owner may still be offline. Only its explicit retirement or
// committed address change makes the observed version available.
func available(ctx context.Context, r reg.Registry, c reg.Claim, ip netip.Addr) (*api.ConfigMap, bool, error) {
	owner, cm, err := r.Claim(ctx, r.IP(ip))
	if kerrors.IsNotFound(err) {
		return nil, true, nil
	}
	if err != nil {
		return nil, false, err
	}
	if owner.Matches(c) {
		return cm, true, nil
	}
	busy, err := r.InUse(ctx, owner, ip)
	return cm, !busy, err
}

func allocate(ctx context.Context, r reg.Registry, c reg.Claim, pool netip.Prefix) (netip.Addr, error) {
	base := binary.BigEndian.Uint32(pool.Addr().AsSlice())
	count := uint32(1)<<(32-pool.Bits()) - 2
	// A retry after a timeout need not walk the same crowded range.
	var seed [4]byte
	if _, err := rand.Read(seed[:]); err != nil {
		return netip.Addr{}, err
	}
	start := binary.BigEndian.Uint32(seed[:]) % count
	for i := range count {
		var raw [4]byte
		binary.BigEndian.PutUint32(raw[:], base+1+(start+i)%count)
		ip := netip.AddrFrom4(raw)
		_, free, err := available(ctx, r, c, ip)
		if err != nil {
			return netip.Addr{}, err
		}
		if free {
			return ip, nil
		}
	}
	return netip.Addr{}, errors.New("worker IPv4 pool exhausted")
}

// The pool selects new assignments only. Keep each existing worker's
// address families and allocated /32 until fenced retirement.
func (s *server) addresses(ctx context.Context, r reg.Registry, w reg.Worker, q request, remote netip.Addr) ([]netip.Addr, error) {
	n := len(w.NodeIPs)
	if n > 0 && !q.accepts(w.NodeIPs) {
		return nil, errors.New("retire a worker before changing its transport or address families")
	}
	if q.Transport == "physical" {
		ip := q.Physical
		if !ip.Is4() || !ip.IsGlobalUnicast() || s.pool.Contains(ip) && !slices.Contains(w.NodeIPs, ip) {
			return nil, conflict
		}
		return []netip.Addr{ip}, nil
	}
	if q.Physical.IsValid() {
		return nil, conflict
	}
	if n == 0 && s.pool.IsValid() != (q.Transport == "mesh-dual") {
		return nil, errors.New("worker address families do not match the current IPv4 pool policy")
	}
	if q.Transport == "mesh-ipv6" {
		return []netip.Addr{remote}, nil
	}
	if n == 2 {
		ip := w.NodeIPs[0]
		if w.State == "active" || len(w.Previous) > 0 {
			return []netip.Addr{ip, remote}, nil
		}
		_, free, err := available(ctx, r, w.Claim, ip)
		if err != nil {
			return nil, err
		}
		if free {
			return []netip.Addr{ip, remote}, nil
		}
		if !s.pool.IsValid() {
			return nil, conflict
		}
	}
	ip, err := allocate(ctx, r, w.Claim, s.pool)
	if err != nil {
		return nil, err
	}
	return []netip.Addr{ip, remote}, nil
}

type reservation struct{ fresh, sameKey, bound, closed, retiring, revoked bool }

func (s *server) reserve(ctx context.Context, q request, key []byte, remote netip.Addr) (reg.Worker, error) {
	var empty reg.Worker
	r := s.registry(s.client)
	if err := r.Header(ctx); err != nil {
		return empty, err
	}
	name := q.NodeName
	w, cm, err := r.Read(ctx, name)
	fresh := kerrors.IsNotFound(err)
	if err != nil && !fresh {
		return empty, err
	}
	facts := reservation{
		fresh:    fresh,
		sameKey:  bytes.Equal(key, w.PublicKey),
		bound:    w.NodeUID != nil,
		closed:   slices.Contains(s.ClosedPools, strings.Split(name, ".")[1]),
		retiring: slices.Contains(s.Retired, name),
		revoked:  w.State == "retired" || slices.Contains(s.Revoked, name),
	}
	if !mayReserve[facts] {
		if facts.revoked && facts.sameKey {
			return empty, reg.ErrRetired
		}
		if facts.closed && !facts.bound {
			return empty, fmt.Errorf("pool closed to new workers: %s", name)
		}
		return empty, conflict
	}
	if fresh {
		// A key claim may outlive any number of address changes, including
		// retirement. A missing name can never justify reusing that key.
		if _, _, err := r.Claim(ctx, r.Key(key)); !kerrors.IsNotFound(err) {
			if err != nil {
				return empty, err
			}
			return empty, conflict
		}
		w = reg.Worker{Claim: reg.Claim{Header: reg.Header{Version: 2, Cluster: s.Cluster}, NodeName: name, PublicKey: key}}
	}
	if w.State == "active" {
		if err := r.Verify(ctx, w, cm); err != nil {
			return empty, err
		}
	}
	node, err := s.client.Nodes().Get(ctx, name, meta.GetOptions{})
	if err != nil && !kerrors.IsNotFound(err) {
		return empty, err
	}
	if w.NodeUID != nil && (err != nil || node.UID != *w.NodeUID) {
		return empty, fmt.Errorf("the Node of %s was deleted. Retire this name and start a worker on empty storage", name)
	}
	bind := false
	if err == nil {
		if fresh || w.State == "pending" && len(w.Previous) == 0 || node.DeletionTimestamp != nil || node.UID == "" {
			return empty, conflict
		}
		if w.NodeUID == nil {
			bind = true
			w.NodeUID = &node.UID
		}
	}
	ips, err := s.addresses(ctx, r, w, q, remote)
	if err != nil {
		return empty, err
	}
	renewal := w.State == "active" && slices.Equal(ips, w.NodeIPs) && !bind
	// A bootstrap token for an unbound worker still admits a new Node.
	// Bound workers can renew across a change to the pool policy.
	if !renewal || w.NodeUID == nil {
		if err := s.authorized(ctx); err != nil {
			return empty, err
		}
	}
	uid, err := s.account(ctx, s.BootstrapNamespace, name, w.BootstrapUID)
	if err != nil {
		return empty, err
	}
	w.BootstrapUID = uid
	if renewal {
		return w, nil
	}
	if fresh || !slices.Equal(ips, w.NodeIPs) {
		// Pin the key in the name before acquiring any secondary claim.
		// The old addresses stay reserved until this proposal commits.
		if w.State == "active" {
			w.Previous = w.NodeIPs
		}
		w.NodeIPs, w.State = ips, "pending"
		cm, err = write(ctx, r, cm, r.Node(name), "worker.json", w, false, "")
		if err != nil {
			return empty, err
		}
	}
	if w.State == "pending" {
		if err := pin(ctx, r, w); err != nil {
			return empty, err
		}
		for _, ip := range ips {
			claim, free, err := available(ctx, r, w.Claim, ip)
			if err != nil {
				return empty, err
			}
			if !free {
				return empty, conflict
			}
			// Even when reclaiming our own previous address, change the claim's
			// revision. A contender that observed its earlier release must lose.
			if _, err = write(ctx, r, claim, r.IP(ip), "claim.json", w.Claim, false, cm.ResourceVersion); err != nil {
				return empty, err
			}
		}
	}
	if err := s.member(q, remote); err != nil {
		return empty, err
	}
	if err := s.authorized(ctx); err != nil {
		return empty, err
	}
	if err := r.Verify(ctx, w, cm); err != nil {
		return empty, err
	}
	w.State, w.Previous = "active", nil
	_, err = write(ctx, r, cm, r.Node(name), "worker.json", w, false, "")
	return w, err
}
