package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"log"
	"math/big"
	"net/http"
	"net/netip"
	"os"
	"os/user"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	reg "k8s.io/kubernetes/pkg/idrenrollment"
)

type client struct {
	State, IdentityFile, ID, Cluster, Transport string
	// Group of the credentials that kubelet reads. A kubelet in a user
	// namespace of its own is not host root and reads them through it.
	KubeletGroup            string
	Agent                   bool
	API, Registrar          endpoint
	ServingIssuers, Metrics string
}

// The new HTTPS certificate is no better than the old one. Until the
// controller manager has the deployed authority, ask once a minute.
var untrusted = errors.New("the cluster signed the HTTPS certificate with an authority that the worker's servingIssuers do not contain")

type identity struct {
	Version  int          `json:"version"`
	NodeName string       `json:"nodeName"`
	NodeIPs  []netip.Addr `json:"nodeIPs"`
}
type assignment struct {
	identity
	PublicKey []byte `json:"publicKey"`
}
type owner struct {
	Version  int    `json:"version"`
	Cluster  string `json:"cluster"`
	NodeName string `json:"nodeName"`
	Seed     []byte `json:"seed"`
}

func (c client) owner(name string, create bool) (owner, error) {
	path := c.State + "/owner.json"
	var o owner
	err := readJSON(path, &o)
	if os.IsNotExist(err) && create {
		for _, p := range []string{"assignment.json", "binding.json", "serving/pair.pem", "agent/token", "bootstrap/token"} {
			if _, err := os.Stat(c.State + "/" + p); !os.IsNotExist(err) {
				return o, errors.New("missing durable worker key beside existing state")
			}
		}
		seed := make([]byte, ed25519.SeedSize)
		if _, err := rand.Read(seed); err != nil {
			return o, err
		}
		o = owner{1, c.Cluster, name, seed}
		err = c.store(path, o)
	}
	if err != nil {
		return o, err
	}
	if o.Version != 1 || o.Cluster != c.Cluster || !reg.Canonical(o.NodeName) || name != "" && name != o.NodeName || len(o.Seed) != ed25519.SeedSize {
		return o, conflict
	}
	return o, nil
}

func (c client) lock(wait bool) (*os.File, error) {
	if err := os.MkdirAll(c.State, 0700); err != nil {
		return nil, err
	}
	d, err := os.Open(c.State)
	if err != nil {
		return nil, err
	}
	flags := syscall.LOCK_EX
	if !wait {
		flags |= syscall.LOCK_NB
	}
	if err := syscall.Flock(int(d.Fd()), flags); err != nil {
		d.Close()
		return nil, err
	}
	if err := c.grant(); err != nil {
		d.Close()
		return nil, err
	}
	return d, nil
}

// Kubelet's bootstrap token and serving pair are readable by its group.
// The rest of the state stays with root; others may only traverse.
func (c client) grant() error {
	if c.KubeletGroup == "" {
		return nil
	}
	gid, err := c.kubeletGID()
	if err != nil {
		return err
	}
	if err := os.Chmod(c.State, c.stateMode()); err != nil {
		return err
	}
	for _, dir := range []string{"bootstrap", "serving"} {
		for _, path := range []string{c.State + "/" + dir, c.State + "/" + dir + "/" + kubeletFiles[dir]} {
			info, err := os.Lstat(path)
			if os.IsNotExist(err) {
				continue
			} else if err != nil {
				return err
			}
			mode := os.FileMode(0640)
			if info.IsDir() {
				mode = 0750
			} else if !info.Mode().IsRegular() {
				return fmt.Errorf("unexpected file type at %s", path)
			}
			if err := os.Lchown(path, 0, gid); err != nil {
				return err
			}
			if err := os.Chmod(path, mode); err != nil {
				return err
			}
		}
	}
	return nil
}

var kubeletFiles = map[string]string{"bootstrap": "token", "serving": "pair.pem"}

func (c client) publishKubelet(path string, data []byte) error {
	if c.KubeletGroup == "" {
		return publish(path, data)
	}
	gid, err := c.kubeletGID()
	if err != nil {
		return err
	}
	return publishFor(path, data, gid, 0750)
}

// Kubelet traverses the state directory to its group's files. The rest of
// the state stays with root.
func (c client) stateMode() os.FileMode {
	if c.KubeletGroup == "" {
		return 0700
	}
	return 0711
}

// Stores a file of the state directory itself.
func (c client) store(path string, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return publishFor(path, data, -1, c.stateMode())
}

func (c client) kubeletGID() (int, error) {
	g, err := user.LookupGroup(c.KubeletGroup)
	if err != nil {
		return 0, err
	}
	return strconv.Atoi(g.Gid)
}

func meshIP() (netip.Addr, error) {
	// The service preset excludes AF_NETLINK.
	addresses, err := os.ReadFile("/proc/net/if_inet6")
	if err != nil {
		return netip.Addr{}, err
	}
	var found netip.Addr
	for line := range strings.SplitSeq(string(addresses), "\n") {
		f := strings.Fields(line)
		if len(f) != 6 || f[5] != "idr-mesh" || f[2] != "80" || f[3] != "00" {
			continue
		}
		raw, err := hex.DecodeString(f[0])
		if found.IsValid() || err != nil || len(raw) != 16 {
			return netip.Addr{}, errors.New("ambiguous mesh address")
		}
		found = netip.AddrFrom16([16]byte(raw))
	}
	if !found.IsValid() {
		return found, errors.New("waiting for mesh address")
	}
	return found, nil
}

func (c client) localName() (string, error) {
	var label struct {
		Version int
		State   string
	}
	if err := readJSON("/run/idr-mesh/host/instance.json", &label); err != nil {
		return "", err
	}
	name := label.State + "." + c.ID + ".mesh"
	if label.Version != 1 || !reg.Canonical(name) {
		return "", errors.New("invalid mesh instance name")
	}
	return name, nil
}

func (q request) accepts(ips []netip.Addr) bool {
	switch q.Transport {
	case "physical":
		return len(ips) == 1 && ips[0].Is4()
	case "mesh-ipv6":
		return len(ips) == 1 && ips[0].Is6()
	case "mesh-dual":
		return len(ips) == 2 && ips[0].Is4() && ips[0].IsPrivate() && ips[1].Is6()
	}
	return false
}

func (c client) valid(assigned identity, q request) bool {
	ips := assigned.NodeIPs
	if assigned.Version != 1 || assigned.NodeName != q.NodeName || !q.accepts(ips) {
		return false
	}
	if c.Transport == "physical" {
		return slices.Equal(ips, []netip.Addr{q.Physical})
	}
	ip, err := meshIP()
	return err == nil && ips[len(ips)-1] == ip
}

func (c client) prepare(ctx context.Context, args []string) error {
	name, err := c.localName()
	if err != nil {
		return err
	}
	q := request{Cluster: c.Cluster, NodeName: name, Transport: c.Transport, Agent: c.Agent}
	if c.Transport == "physical" {
		if len(args) != 2 || args[0] != "--physical-ip" {
			return errors.New("expected --physical-ip IP")
		}
		ip, err := netip.ParseAddr(args[1])
		if err != nil || !ip.Is4() || !ip.IsGlobalUnicast() {
			return errors.New("invalid physical address")
		}
		q.Physical = ip
	} else if len(args) != 0 {
		return errors.New("unexpected worker arguments")
	} else if _, err := meshIP(); err != nil {
		// An absent address during cold boot is not a reassignment.
		return err
	}
	lock, err := c.lock(false)
	if err != nil {
		return err
	}
	defer lock.Close()
	o, err := c.owner(name, true)
	if err != nil {
		return err
	}
	var cached assignment
	pub := ed25519.NewKeyFromSeed(o.Seed).Public().(ed25519.PublicKey)
	path := c.State + "/assignment.json"
	if err = readJSON(path, &cached); err == nil {
		if cached.Version != 1 || cached.NodeName != name || !bytes.Equal(cached.PublicKey, pub) {
			return conflict
		}
		if c.valid(cached.identity, q) {
			if _, err := c.leaf(name); err != nil {
				return err
			}
			if _, err := os.Stat(c.State + "/bootstrap/token"); err != nil {
				return err
			}
			return output(cached.identity)
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	res, err := c.exchange(ctx, o, q)
	if err != nil {
		return err
	}
	assigned := identity{1, name, res.NodeIPs}
	if _, err = c.install(ctx, res, false); err != nil {
		return err
	}
	if err = c.store(path, assignment{assigned, pub}); err != nil {
		return err
	}
	return output(assigned)
}

func (c client) exchange(ctx context.Context, o owner, q request) (response, error) {
	var res response
	key := ed25519.NewKeyFromSeed(o.Seed)
	pub := key.Public().(ed25519.PublicKey)
	now := time.Now()
	leaf := x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: now.Add(-time.Minute), NotAfter: now.Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, &leaf, &leaf, pub, key)
	if err != nil {
		return res, err
	}
	roots := x509.NewCertPool()
	ca, err := os.ReadFile(c.Registrar.CAFile)
	if err != nil {
		return res, err
	}
	if !roots.AppendCertsFromPEM(ca) {
		return res, errors.New("invalid registrar CA")
	}
	transport := &http.Transport{TLSClientConfig: &tls.Config{
		RootCAs: roots, ServerName: c.Registrar.TLSServerName, MinVersion: tls.VersionTLS13,
		Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}},
	}}
	defer transport.CloseIdleConnections()
	data, err := json.Marshal(q)
	if err != nil {
		return res, err
	}
	ctx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "POST", c.Registrar.Server+"/v1/enroll", bytes.NewReader(data))
	if err != nil {
		return res, err
	}
	resp, err := transport.RoundTrip(req)
	if err != nil {
		return res, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusGone {
		return res, reg.ErrRetired
	}
	if resp.StatusCode != http.StatusOK {
		return res, fmt.Errorf("registrar returned %s", resp.Status)
	}
	if err = json.NewDecoder(resp.Body).Decode(&res); err != nil {
		return res, err
	}
	b := res.Binding
	if b.Version != 1 || b.Cluster != c.Cluster || !bytes.Equal(pub, b.PublicKey) || !c.valid(identity{b.Version, b.NodeName, res.NodeIPs}, q) || res.Bootstrap == "" || !res.Expires.After(now) || (res.Agent != "") != (q.Agent && b.NodeUID != "") {
		return res, conflict
	}
	var prior binding
	if err := readJSON(c.State+"/binding.json", &prior); err == nil {
		if prior.NodeName != b.NodeName || prior.Version != 1 || prior.Cluster != c.Cluster || prior.NodeUID != b.NodeUID || !bytes.Equal(prior.PublicKey, pub) {
			return res, conflict
		}
	} else if !os.IsNotExist(err) {
		return res, err
	}
	return res, nil
}

func (c client) leaf(name string) (time.Duration, error) {
	path := c.State + "/serving/pair.pem"
	data, err := os.ReadFile(path)
	if err != nil {
		return 0, err
	}
	leaf, err := servingLeaf(data, name)
	if err != nil {
		return 0, err
	}
	info, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	// The signer backdates NotBefore. Schedule from actual receipt instead.
	return time.Until(leaf.NotAfter.Add(-leaf.NotAfter.Sub(info.ModTime()) / 3)), nil
}

// Whether a certificate of the deployed bundle signed the HTTPS
// certificate, as the API servers judge it. The time is the renewal's
// concern. Without a bundle to read there is nothing to judge by. Only the
// renewal has one: prepare leaves the judgement to it.
func (c client) servingBacked() bool {
	if c.ServingIssuers == "" {
		return true
	}
	bundle, err := os.ReadFile(c.ServingIssuers)
	if err != nil {
		log.Printf("Cannot check the authority of the HTTPS certificate: %v", err)
		return true
	}
	leaf, err := firstCertificate(c.State + "/serving/pair.pem")
	if err != nil {
		return true
	}
	for rest := bundle; ; {
		var block *pem.Block
		if block, rest = pem.Decode(rest); block == nil {
			return false
		}
		if block.Type != "CERTIFICATE" {
			continue
		}
		if issuer, err := x509.ParseCertificate(block.Bytes); err == nil && leaf.CheckSignatureFrom(issuer) == nil {
			return true
		}
	}
}

type validity struct {
	credential string
	start, end time.Time
}

// When the credentials expire, for an alert while their renewal fails.
func (c client) report(failures int, retired bool) {
	if c.Metrics == "" {
		return
	}
	var measured []validity
	// The two files are replaced separately. A failed write can leave
	// Cilium with the previous token after the bootstrap token renewed.
	var tokens validity
	for _, dir := range []string{"bootstrap", "agent"} {
		if dir == "agent" && !c.Agent {
			continue
		}
		token, err := os.ReadFile(c.State + "/" + dir + "/token")
		if err != nil {
			continue
		}
		if v, ok := tokenValidity(token); ok && (tokens.end.IsZero() || v.end.Before(tokens.end)) {
			tokens = v
		}
	}
	if !tokens.end.IsZero() {
		measured = append(measured, tokens)
	}
	path := c.State + "/serving/pair.pem"
	if leaf, err := firstCertificate(path); err == nil {
		// Renewal counts from receipt, as the signer backdates NotBefore.
		if info, err := os.Stat(path); err == nil {
			measured = append(measured, validity{"HTTPS certificate", info.ModTime(), leaf.NotAfter})
		}
	}
	// No one renews the credentials of a retired worker.
	if retired {
		measured = nil
	}
	var b strings.Builder
	fmt.Fprintf(&b, "# HELP idr_kubernetes_enrollment_renewal_failures_total Failed renewals since the service started.\n# TYPE idr_kubernetes_enrollment_renewal_failures_total counter\nidr_kubernetes_enrollment_renewal_failures_total %d\n", failures)
	for _, metric := range []struct {
		name, help string
		at         func(validity) time.Time
	}{
		{"idr_kubernetes_enrollment_credential_start_seconds", "When the worker received the credential, in seconds since the epoch.", func(v validity) time.Time { return v.start }},
		{"idr_kubernetes_enrollment_credential_expiry_seconds", "When the credential expires, in seconds since the epoch.", func(v validity) time.Time { return v.end }},
	} {
		fmt.Fprintf(&b, "# HELP %s %s\n# TYPE %s gauge\n", metric.name, metric.help, metric.name)
		for _, v := range measured {
			fmt.Fprintf(&b, "%s{credential=%q} %d\n", metric.name, v.credential, metric.at(v).Unix())
		}
	}
	if err := publish(c.Metrics, []byte(b.String())); err != nil {
		log.Printf("metrics: %v", err)
	}
}

func tokenValidity(token []byte) (validity, bool) {
	parts := strings.Split(strings.TrimSpace(string(token)), ".")
	if len(parts) != 3 {
		return validity{}, false
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	var claims struct {
		IssuedAt int64 `json:"iat"`
		Expiry   int64 `json:"exp"`
	}
	if err != nil || json.Unmarshal(payload, &claims) != nil || claims.Expiry == 0 {
		return validity{}, false
	}
	return validity{"API tokens", time.Unix(claims.IssuedAt, 0), time.Unix(claims.Expiry, 0)}, true
}

func firstCertificate(path string) (*x509.Certificate, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	for rest := data; ; {
		var block *pem.Block
		if block, rest = pem.Decode(rest); block == nil {
			return nil, errors.New("no certificate in " + path)
		}
		if block.Type == "CERTIFICATE" {
			return x509.ParseCertificate(block.Bytes)
		}
	}
}

func (c client) install(ctx context.Context, res response, rotate bool) (time.Duration, error) {
	if err := c.publishKubelet(c.State+"/bootstrap/token", []byte(res.Bootstrap)); err != nil {
		return 0, err
	}
	b := res.Binding
	if b.NodeUID != "" {
		path := c.State + "/binding.json"
		if _, err := os.Stat(path); os.IsNotExist(err) {
			if err := c.store(path, b); err != nil {
				return 0, err
			}
		} else if err != nil {
			return 0, err
		}
		if res.Agent != "" {
			if err := publish(c.State+"/agent/token", []byte(res.Agent)); err != nil {
				return 0, err
			}
		}
	}
	due, err := c.leaf(b.NodeName)
	cutOff := err == nil && !c.servingBacked()
	if cutOff {
		log.Print("No deployed authority backs the HTTPS certificate. Requesting a new one.")
	}
	if rotate || err != nil || due <= 0 || cutOff {
		ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
		defer cancel()
		if err := c.serveCert(ctx, b.NodeName, res.Bootstrap); err != nil {
			return 0, err
		}
		due, err = c.leaf(b.NodeName)
		if err != nil {
			return 0, err
		}
		if !c.servingBacked() {
			return 0, untrusted
		}
	}
	if b.NodeUID == "" {
		return 5 * time.Second, nil
	}
	return min(due, time.Until(res.Expires)*2/3), nil
}

func (c client) refresh(ctx context.Context, rotate bool) (time.Duration, error) {
	lock, err := c.lock(rotate)
	if err != nil {
		return 0, err
	}
	defer lock.Close()
	name, err := c.localName()
	if err != nil {
		return 0, err
	}
	o, err := c.owner(name, false)
	if err != nil {
		return 0, err
	}
	var active identity
	if err = readJSON(c.IdentityFile, &active); err != nil {
		return 0, err
	}
	q := request{Cluster: c.Cluster, NodeName: name, Transport: c.Transport, Agent: c.Agent}
	if q.Transport == "physical" && len(active.NodeIPs) == 1 {
		q.Physical = active.NodeIPs[0]
	}
	if !c.valid(active, q) {
		return 0, conflict
	}
	res, err := c.exchange(ctx, o, q)
	if err != nil {
		return 0, err
	}
	if !slices.Equal(active.NodeIPs, res.NodeIPs) {
		return 0, conflict
	}
	return c.install(ctx, res, rotate)
}
