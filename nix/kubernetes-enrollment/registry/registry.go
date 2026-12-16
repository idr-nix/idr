// Package idrenrollment is the read-only authorization path shared by the
// registrar, the CSR approver and the drain controller.
package idrenrollment

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base32"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"regexp"
	"slices"
	"strings"

	api "k8s.io/api/core/v1"
	kerrors "k8s.io/apimachinery/pkg/api/errors"
	meta "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	core "k8s.io/client-go/kubernetes/typed/core/v1"
	strict "sigs.k8s.io/json"
)

type Registry struct {
	Maps               core.ConfigMapInterface
	Cluster, ConfigMap string
}

type Header struct {
	Version int    `json:"version"`
	Cluster string `json:"cluster"`
}

type Claim struct {
	Header
	NodeName  string `json:"nodeName"`
	PublicKey []byte `json:"publicKey"`
}

type Worker struct {
	Claim
	State        string       `json:"state"`
	BootstrapUID types.UID    `json:"bootstrapUID"`
	NodeUID      *types.UID   `json:"nodeUID"`
	NodeIPs      []netip.Addr `json:"nodeIPs"`
	Previous     []netip.Addr `json:"previous,omitempty"`
}

var canonical = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,43}[a-z0-9])?\.[a-f0-9]{12}\.mesh$`)
var ErrRetired = errors.New("worker permanently retired")

func Canonical(name string) bool           { return canonical.MatchString(name) }
func (r Registry) Node(name string) string { return r.ConfigMap + ".node." + name }
func (r Registry) Key(key []byte) string {
	sum := sha256.Sum256(key)
	return r.ConfigMap + ".key." + strings.ToLower(base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(sum[:]))
}
func (r Registry) IP(ip netip.Addr) string {
	return r.ConfigMap + ".ip." + hex.EncodeToString(ip.AsSlice())
}
func (c Claim) Matches(other Claim) bool {
	return c.Header == other.Header && c.NodeName == other.NodeName && bytes.Equal(c.PublicKey, other.PublicKey)
}

func (r Registry) load(ctx context.Context, name, field string, out any) (*api.ConfigMap, error) {
	cm, err := r.Maps.Get(ctx, name, meta.GetOptions{})
	if err != nil {
		return nil, err
	}
	issues, err := strict.UnmarshalStrict([]byte(cm.Data[field]), out)
	if cm.DeletionTimestamp != nil || cm.ResourceVersion == "" || cm.UID == "" || err != nil || len(issues) != 0 {
		return nil, fmt.Errorf("invalid enrollment record %s", name)
	}
	return cm, nil
}

func (r Registry) Header(ctx context.Context) error {
	var h Header
	cm, err := r.load(ctx, r.ConfigMap, "registry.json", &h)
	if err != nil {
		return err
	}
	if h.Version != 2 || h.Cluster == "" || h.Cluster != r.Cluster || cm.Immutable == nil || !*cm.Immutable {
		return errors.New("wrong or mutable registry header")
	}
	return nil
}

func (r Registry) valid(c Claim) bool {
	return c.Version == 2 && c.Cluster == r.Cluster && Canonical(c.NodeName) && len(c.PublicKey) == ed25519.PublicKeySize
}

func validIPs(ips []netip.Addr) bool {
	if len(ips) < 1 || len(ips) > 2 || len(ips) == 2 && (!ips[0].Is4() || !ips[1].Is6()) {
		return false
	}
	for _, ip := range ips {
		if !ip.IsGlobalUnicast() || ip.Is4In6() || ip.Zone() != "" {
			return false
		}
	}
	return true
}

func (r Registry) Read(ctx context.Context, name string) (Worker, *api.ConfigMap, error) {
	var w Worker
	if !Canonical(name) {
		return w, nil, errors.New("invalid enrollment name")
	}
	cm, err := r.load(ctx, r.Node(name), "worker.json", &w)
	if err != nil {
		return w, nil, err
	}
	// Missing and explicitly unbound are different. An omitted UID must
	// never downgrade a registered Node to first bootstrap.
	var fields map[string]json.RawMessage
	if json.Unmarshal([]byte(cm.Data["worker.json"]), &fields) != nil || fields["nodeUID"] == nil ||
		!r.valid(w.Claim) || w.NodeName != name || w.BootstrapUID == "" ||
		w.NodeUID != nil && (*w.NodeUID == "" || *w.NodeUID == w.BootstrapUID) ||
		!slices.Contains([]string{"active", "pending", "retired"}, w.State) ||
		!validIPs(w.NodeIPs) || len(w.Previous) > 0 && (w.State != "pending" || !validIPs(w.Previous)) {
		return w, nil, fmt.Errorf("invalid worker %s", name)
	}
	return w, cm, nil
}

func (r Registry) Claim(ctx context.Context, object string) (Claim, *api.ConfigMap, error) {
	var c Claim
	cm, err := r.load(ctx, object, "claim.json", &c)
	if err != nil {
		return c, nil, err
	}
	if !r.valid(c) || strings.HasPrefix(object, r.ConfigMap+".key.") && (object != r.Key(c.PublicKey) || cm.Immutable == nil || !*cm.Immutable) {
		return c, nil, fmt.Errorf("invalid claim %s", object)
	}
	return c, cm, nil
}

func (r Registry) Verify(ctx context.Context, w Worker, cm *api.ConfigMap) error {
	if err := r.Header(ctx); err != nil {
		return err
	}
	key, _, err := r.Claim(ctx, r.Key(w.PublicKey))
	if err != nil {
		return err
	}
	if !key.Matches(w.Claim) {
		return errors.New("conflicting enrollment key")
	}
	for _, ip := range w.NodeIPs {
		owner, _, err := r.Claim(ctx, r.IP(ip))
		if err != nil {
			return err
		}
		if !owner.Matches(w.Claim) {
			return fmt.Errorf("conflicting enrollment address %s", ip)
		}
	}
	// Writers reserve addresses in the name record before claiming them,
	// and may only take unreserved addresses. Recheck the name after all
	// claim reads to fence retirement and concurrent address changes.
	current, err := r.Maps.Get(ctx, r.Node(w.NodeName), meta.GetOptions{})
	if err != nil {
		return err
	}
	if current.DeletionTimestamp != nil || current.UID != cm.UID || current.ResourceVersion != cm.ResourceVersion {
		return errors.New("worker changed during authorization")
	}
	return nil
}

func (r Registry) Active(ctx context.Context, name string) (Worker, error) {
	w, cm, err := r.Read(ctx, name)
	if err != nil {
		return Worker{}, err
	}
	switch w.State {
	case "retired":
		return Worker{}, ErrRetired
	case "pending":
		return Worker{}, errors.New("pending worker registration")
	}
	if err := r.Verify(ctx, w, cm); err != nil {
		return Worker{}, err
	}
	return w, nil
}

// InUse is called after reading the IP claim and before a conditional
// update of that exact version. An absent owner is not evidence of release.
func (r Registry) InUse(ctx context.Context, c Claim, ip netip.Addr) (bool, error) {
	w, _, err := r.Read(ctx, c.NodeName)
	if err != nil {
		return false, err
	}
	if !w.Matches(c) {
		return false, errors.New("address owner mismatch")
	}
	return w.State != "retired" && (slices.Contains(w.NodeIPs, ip) || slices.Contains(w.Previous, ip)), nil
}

func (r Registry) CheckStatic(ctx context.Context, names []string, ips []netip.Addr) error {
	if err := r.Header(ctx); err != nil {
		return err
	}
	for _, name := range names {
		if !Canonical(name) {
			continue
		}
		_, err := r.Maps.Get(ctx, r.Node(name), meta.GetOptions{})
		if err == nil {
			return fmt.Errorf("reserved enrollment name %s", name)
		}
		if !kerrors.IsNotFound(err) {
			return err
		}
	}
	for _, ip := range ips {
		c, _, err := r.Claim(ctx, r.IP(ip))
		if kerrors.IsNotFound(err) {
			continue
		}
		if err != nil {
			return err
		}
		used, err := r.InUse(ctx, c, ip)
		if err != nil {
			return err
		}
		if used {
			return fmt.Errorf("conflicting enrollment address %s", ip)
		}
	}
	return nil
}
