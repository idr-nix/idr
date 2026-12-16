package main

import (
	"context"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"fmt"
	"log"
	"net/netip"
	"slices"
	"strings"

	cert "k8s.io/api/certificates/v1"
	v1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	core "k8s.io/client-go/kubernetes/typed/core/v1"
	"k8s.io/kubernetes/pkg/idrenrollment"
)

type authority struct {
	Cluster, Namespace, ConfigMap, BootstrapNamespace string
}

type registry struct {
	reader             idrenrollment.Registry
	bootstrapNamespace string
	api                core.CoreV1Interface
	reserved           map[string]string
}

func (r registry) checkStatic(ctx context.Context, profile *x509.CertificateRequest) error {
	name := strings.TrimPrefix(profile.Subject.CommonName, "system:node:")
	names := profile.DNSNames
	if !slices.Contains(names, name) {
		names = append(slices.Clone(names), name)
	}
	ips := make([]netip.Addr, 0, len(profile.IPAddresses))
	for _, ip := range profile.IPAddresses {
		addr, ok := netip.AddrFromSlice(ip)
		if !ok {
			return fmt.Errorf("invalid address for %s", name)
		}
		ips = append(ips, addr.Unmap())
	}
	return r.reader.CheckStatic(ctx, names, ips)
}

func (r registry) allows(ctx context.Context, csr *cert.CertificateSigningRequest) (bool, error) {
	// Derive the only possible template from the authenticated requester,
	// never from a requested subject, SAN, or Node status.
	spec := csr.Spec
	name, bootstrap := strings.CutPrefix(spec.Username, "system:serviceaccount:"+r.bootstrapNamespace+":")
	if bootstrap {
		if spec.UID == "" || !slices.Contains(spec.Groups, "system:serviceaccounts:"+r.bootstrapNamespace) {
			return false, nil
		}
	} else {
		var node bool
		name, node = strings.CutPrefix(spec.Username, "system:node:")
		if !node || !slices.Contains(spec.Groups, "system:nodes") {
			return false, nil
		}
	}
	if !idrenrollment.Canonical(name) || r.reserved[name] != "" {
		return false, nil
	}
	profile := &x509.CertificateRequest{Subject: pkix.Name{CommonName: "system:node:" + name, Organization: []string{"system:nodes"}}}
	switch spec.SignerName {
	case cert.KubeAPIServerClientKubeletSignerName:
		if !matches(spec, profile, cert.UsageClientAuth) {
			return false, nil
		}
	case cert.KubeletServingSignerName:
		profile.DNSNames = []string{name}
		if !bootstrap || !matches(spec, profile, cert.UsageServerAuth) {
			return false, nil
		}
	default:
		return false, nil
	}
	w, err := r.reader.Active(ctx, name)
	if errors.Is(err, idrenrollment.ErrRetired) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if bootstrap && string(w.BootstrapUID) != spec.UID {
		return false, nil
	}
	for _, ip := range w.NodeIPs {
		if r.reserved[ip.String()] != "" {
			return false, fmt.Errorf("enrolled worker %s conflicts with a static address", name)
		}
	}
	// Bootstrap precedes Node creation. Once bound, even a valid node
	// certificate authenticates only the name, which a replacement can reuse.
	if w.NodeUID == nil {
		return true, nil
	}
	var live v1.Node
	err = r.api.RESTClient().Get().Resource("nodes").Name(name).MaxRetries(0).Do(ctx).Into(&live)
	if err != nil && !apierrors.IsNotFound(err) {
		return false, err
	}
	if err != nil || live.DeletionTimestamp != nil || live.UID != *w.NodeUID {
		log.Printf("CSR %s: no matching live Node for %s", csr.Name, name)
		return false, nil
	}
	return true, nil
}
