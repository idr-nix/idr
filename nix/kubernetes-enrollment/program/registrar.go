package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	auth "k8s.io/api/authentication/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	meta "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	coordination "k8s.io/client-go/kubernetes/typed/coordination/v1"
	core "k8s.io/client-go/kubernetes/typed/core/v1"
	rbac "k8s.io/client-go/kubernetes/typed/rbac/v1"
	reg "k8s.io/kubernetes/pkg/idrenrollment"
)

type registrar struct {
	authority
	Workers                                                         map[string]string
	IPv4Pool, Prefix, BootstrapNamespace, AgentNamespace, AgentRole string
	Role, Digest, Cert, Key, Metrics                                string
	Port                                                            int
	Retired, Revoked, ClosedPools                                   []string
}
type server struct {
	registrar
	pool            netip.Prefix
	client          *core.CoreV1Client
	rbac            rbac.RbacV1Interface
	leases          *coordination.CoordinationV1Client
	renewals        map[string]renewal // Only for retirements
	issued, refused tally
}
type tally struct{ requests, nanoseconds atomic.Int64 }

type request struct {
	Cluster, NodeName, Transport string
	Physical                     netip.Addr
	Agent                        bool
}
type response struct {
	Binding          binding
	NodeIPs          []netip.Addr
	Bootstrap, Agent string
	Expires          time.Time
}

func (r registrar) poolPrefix() (netip.Prefix, error) {
	if r.IPv4Pool == "" {
		return netip.Prefix{}, nil
	}
	p, err := netip.ParsePrefix(r.IPv4Pool)
	if err != nil || !p.Addr().Is4() || p != p.Masked() || p.Bits() > 30 || !p.Addr().IsPrivate() || !p.Addr().IsGlobalUnicast() {
		return netip.Prefix{}, errors.New("ipv4Pool must be a private, aligned IPv4 network with usable host addresses")
	}
	for _, network := range []string{"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"} {
		block := netip.MustParsePrefix(network)
		if block.Contains(p.Addr()) && block.Bits() <= p.Bits() {
			return p, nil
		}
	}
	return netip.Prefix{}, errors.New("ipv4Pool extends outside private space")
}

func (r registrar) connect() (*server, error) {
	pool, err := r.poolPrefix()
	if err != nil {
		return nil, err
	}
	cfg, err := r.clientConfig()
	if err != nil {
		return nil, err
	}
	client, err := core.NewForConfig(cfg)
	if err != nil {
		return nil, err
	}
	roles, err := rbac.NewForConfig(cfg)
	if err != nil {
		return nil, err
	}
	leases, err := coordination.NewForConfig(cfg)
	if err != nil {
		return nil, err
	}
	return &server{registrar: r, pool: pool, client: client, rbac: roles, leases: leases, renewals: map[string]renewal{}}, nil
}

func (r registrar) serve() error {
	s, err := r.connect()
	if err != nil {
		return err
	}
	go s.retirements()
	// A fresh TLS CertificateVerify proves possession of the raw public key
	// on this connection. The peer file identifies the mesh member, and the
	// registry pins the key independently of mesh leases and WireGuard rekeys.
	listener, err := net.Listen("tcp6", fmt.Sprintf("[::]:%d", r.Port))
	if err != nil {
		return err
	}
	defer listener.Close()
	httpServer := http.Server{Handler: s, ReadTimeout: 10 * time.Second, WriteTimeout: 30 * time.Second,
		TLSConfig: &tls.Config{MinVersion: tls.VersionTLS13, ClientAuth: tls.RequireAnyClientCert, SessionTicketsDisabled: true}}
	httpServer.SetKeepAlivesEnabled(false)
	return httpServer.ServeTLS(listener, r.Cert, r.Key)
}

type peerMatch struct{ found, name, address bool }

func (s *server) member(q request, ip netip.Addr) error {
	if q.Cluster != s.Cluster || !reg.Canonical(q.NodeName) || (q.Agent && s.AgentRole == "") {
		return conflict
	}
	parts := strings.Split(q.NodeName, ".")
	id := parts[1]
	mode := s.Workers[id]
	switch q.Transport {
	case "physical":
		if mode != "physical" {
			return conflict
		}
	case "mesh-dual", "mesh-ipv6":
		if mode != "mesh" {
			return conflict
		}
	default:
		return conflict
	}
	subnet, err := netip.ParsePrefix(fmt.Sprintf("%s:%s:%s:%s::/96", s.Prefix, id[:4], id[4:8], id[8:]))
	if err != nil || !subnet.Contains(ip) || ip == subnet.Addr() {
		return conflict
	}
	// members includes starting workers and retained tunnels. A cached name
	// alone never suffices. Require an inbound connection from its exact /128.
	var peers struct {
		Version int
		Members []struct {
			Name    string
			Address netip.Addr
		}
	}
	if err := readJSON("/run/idr-mesh/peers/"+id+".json", &peers); err != nil {
		return err
	}
	found := false
	for _, m := range peers.Members {
		next, ok := memberStep[peerMatch{found: found, name: m.Name == parts[0], address: m.Address == ip}]
		if !ok {
			return conflict
		}
		found = next
	}
	if peers.Version != 1 || !found {
		return errors.New("no matching named mesh member")
	}
	return nil
}

func (s *server) authorized(ctx context.Context) error {
	role, err := s.rbac.ClusterRoles().Get(ctx, s.Role, meta.GetOptions{})
	if err != nil {
		return err
	}
	if role.DeletionTimestamp != nil || role.Annotations["idr-policy-sha256"] != s.Digest {
		return errors.New("registrar policy is stale")
	}
	return nil
}

// Applying a List can publish the new policy even if the immutable roleRef
// prevented the agent binding from changing. Verify the actual grant too.
func (s *server) agentGrant(ctx context.Context) error {
	b, err := s.rbac.ClusterRoleBindings().Get(ctx, "idr:"+s.AgentNamespace, meta.GetOptions{})
	if err != nil {
		return err
	}
	subject := rbacv1.Subject{APIGroup: rbacv1.GroupName, Kind: "Group", Name: "system:serviceaccounts:" + s.AgentNamespace}
	if b.DeletionTimestamp != nil || b.RoleRef.APIGroup != rbacv1.GroupName || b.RoleRef.Kind != "ClusterRole" || len(b.Subjects) != 1 || b.Subjects[0] != subject {
		return errors.New("agent ClusterRoleBinding does not match the configured grant")
	}
	// During a role change an unchanged worker can renew under the grant
	// bootstrap actually installed. An unrelated binding never suffices.
	if b.RoleRef.Name != s.AgentRole {
		policy, err := s.rbac.ClusterRoles().Get(ctx, s.Role, meta.GetOptions{})
		if err != nil {
			return err
		}
		if policy.DeletionTimestamp != nil || policy.Annotations["idr-agent-grant"] != s.AgentNamespace+"/"+b.RoleRef.Name {
			return errors.New("agent role is not declared by bootstrap or the registrar")
		}
	}
	role, err := s.rbac.ClusterRoles().Get(ctx, b.RoleRef.Name, meta.GetOptions{})
	if err != nil {
		return err
	}
	if role.DeletionTimestamp != nil {
		return errors.New("agent ClusterRole is being deleted")
	}
	return nil
}

func (s *server) issue(ctx context.Context, ns, name string, uid types.UID, node *types.UID) (auth.TokenRequestStatus, error) {
	lifetime := int64(3600)
	req := &auth.TokenRequest{ObjectMeta: meta.ObjectMeta{UID: uid}, Spec: auth.TokenRequestSpec{ExpirationSeconds: &lifetime}}
	if node != nil {
		req.Spec.BoundObjectRef = &auth.BoundObjectReference{APIVersion: "v1", Kind: "Node", Name: name, UID: *node}
	}
	result, err := s.client.ServiceAccounts(ns).CreateToken(ctx, name, req, meta.CreateOptions{})
	if err != nil {
		return auth.TokenRequestStatus{}, err
	}
	return result.Status, nil
}

func (s *server) enroll(ctx context.Context, q request, key ed25519.PublicKey, ip netip.Addr) (response, error) {
	var out response
	if err := s.member(q, ip); err != nil {
		return out, err
	}
	if q.Agent {
		if err := s.agentGrant(ctx); err != nil {
			return out, err
		}
	}
	w, err := s.reserve(ctx, q, key, ip)
	if err != nil {
		return out, err
	}
	out.Binding = binding{Version: 1, Cluster: s.Cluster, NodeName: q.NodeName, PublicKey: key}
	out.NodeIPs = w.NodeIPs
	token, err := s.issue(ctx, s.BootstrapNamespace, q.NodeName, w.BootstrapUID, w.NodeUID)
	if err != nil {
		return out, err
	}
	out.Bootstrap = token.Token
	out.Expires = token.ExpirationTimestamp.Time
	if w.NodeUID != nil {
		out.Binding.NodeUID = *w.NodeUID
		if q.Agent {
			agentUID, err := s.account(ctx, s.AgentNamespace, q.NodeName, "")
			if err != nil {
				return out, err
			}
			agent, err := s.issue(ctx, s.AgentNamespace, q.NodeName, agentUID, w.NodeUID)
			if err != nil {
				return out, err
			}
			out.Agent = agent.Token
			if agent.ExpirationTimestamp.Time.Before(out.Expires) {
				out.Expires = agent.ExpirationTimestamp.Time
			}
		}
	}
	// A replica may have fenced the worker during provisioning. Release no
	// credentials on stale reads or if any part of the authorization changed.
	if err := s.member(q, ip); err != nil {
		return out, err
	}
	if out.Agent != "" {
		if err := s.agentGrant(ctx); err != nil {
			return out, err
		}
	}
	now, err := s.registry(s.client).Active(ctx, q.NodeName)
	if err != nil {
		return out, err
	}
	if now.State != "active" || !bytes.Equal(now.PublicKey, key) || !slices.Equal(w.NodeIPs, now.NodeIPs) || now.BootstrapUID != w.BootstrapUID || !sameUID(now.NodeUID, w.NodeUID) {
		return out, conflict
	}
	return out, nil
}

func sameUID(a, b *types.UID) bool {
	return a == nil && b == nil || a != nil && b != nil && *a == *b
}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var q request
	remote, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil || r.Method != "POST" || r.URL.Path != "/v1/enroll" || len(r.TLS.PeerCertificates) != 1 || json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&q) != nil {
		http.Error(w, "invalid request", 400)
		return
	}
	key, ok := r.TLS.PeerCertificates[0].PublicKey.(ed25519.PublicKey)
	if !ok {
		http.Error(w, "expected Ed25519", 403)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
	defer cancel()
	start := time.Now()
	out, err := s.enroll(ctx, q, key, remote.Addr())
	result := &s.issued
	if err != nil {
		result = &s.refused
	}
	result.requests.Add(1)
	result.nanoseconds.Add(int64(time.Since(start)))
	if err != nil {
		log.Printf("refused enrollment from %s: %v", remote, err)
		status := http.StatusForbidden
		if errors.Is(err, reg.ErrRetired) {
			status = http.StatusGone
		}
		http.Error(w, "enrollment unavailable", status)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(out)
}
