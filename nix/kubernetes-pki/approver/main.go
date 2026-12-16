// Use the same client-go CSR encoder as the kubelet and crypto/x509 as the signer.
package main

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"slices"
	"strings"
	"time"

	cert "k8s.io/api/certificates/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	"k8s.io/apimachinery/pkg/fields"
	"k8s.io/apimachinery/pkg/util/validation"
	certificates "k8s.io/client-go/kubernetes/typed/certificates/v1"
	core "k8s.io/client-go/kubernetes/typed/core/v1"
	rbac "k8s.io/client-go/kubernetes/typed/rbac/v1"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/cache"
	"k8s.io/client-go/tools/clientcmd"
	certutil "k8s.io/client-go/util/cert"
	"k8s.io/client-go/util/workqueue"
	"k8s.io/kubernetes/pkg/idrenrollment"
	netutils "k8s.io/utils/net"
)

type node struct {
	NodeIPs  []string
	DNSNames []string
}

type inventory map[string]*x509.CertificateRequest

func profiles(data []byte, owner map[string]string) (inventory, error) {
	var nodes map[string]node
	if err := json.Unmarshal(data, &nodes); err != nil {
		return nil, err
	}
	result := inventory{}
	for name, n := range nodes {
		if len(validation.IsDNS1123Subdomain(name)) != 0 || len(n.NodeIPs) == 0 {
			return nil, fmt.Errorf("invalid node name or missing IP for %q", name)
		}
		username := "system:node:" + name
		profile := &x509.CertificateRequest{
			Subject:  pkix.Name{CommonName: username, Organization: []string{"system:nodes"}},
			DNSNames: n.DNSNames,
		}
		for _, dns := range n.DNSNames {
			if len(validation.IsDNS1123Subdomain(dns)) != 0 || netutils.ParseIPSloppy(dns) != nil {
				return nil, fmt.Errorf("invalid DNS name %q on %s", dns, name)
			}
			if other, exists := owner[dns]; exists {
				return nil, fmt.Errorf("duplicate DNS name %s on %s and %s", dns, other, name)
			}
			owner[dns] = name
		}
		for _, literal := range n.NodeIPs {
			ip, err := netip.ParseAddr(literal)
			if err != nil || ip.Zone() != "" || ip.Is4In6() || !ip.IsGlobalUnicast() {
				return nil, fmt.Errorf("invalid node IP %q on %s", literal, name)
			}
			if other, exists := owner[ip.String()]; exists {
				return nil, fmt.Errorf("duplicate IP %s on %s and %s", ip, other, name)
			}
			owner[ip.String()] = name
			profile.IPAddresses = append(profile.IPAddresses, net.IP(ip.AsSlice()))
		}
		// Kubelet sorts both sets by their string representation before signing.
		slices.Sort(profile.DNSNames)
		slices.SortFunc(profile.IPAddresses, func(a, b net.IP) int { return strings.Compare(a.String(), b.String()) })
		result[username] = profile
	}
	for name := range nodes {
		if other, exists := owner[name]; exists && other != name {
			return nil, fmt.Errorf("node %s cannot claim node %s as a serving address", other, name)
		}
		owner[name] = name
	}
	return result, nil
}

// Reproduce the complete PKCS#10 request for the authorized template with
// the original public key and signature. Equality also rules out attributes,
// duplicate RDNs and GeneralName forms ignored by the parsed X.509 fields.
type originalSignature struct{ request *x509.CertificateRequest }

func (s originalSignature) Public() crypto.PublicKey { return s.request.PublicKey }
func (s originalSignature) Sign(io.Reader, []byte, crypto.SignerOpts) ([]byte, error) {
	return s.request.Signature, nil
}

func matches(spec cert.CertificateSigningRequestSpec, profile *x509.CertificateRequest, usage cert.KeyUsage) bool {
	if spec.ExpirationSeconds != nil ||
		!slices.Equal(spec.Usages, []cert.KeyUsage{cert.UsageDigitalSignature, usage}) {
		return false
	}
	block, rest := pem.Decode(spec.Request)
	if block == nil || len(rest) != 0 || block.Type != certutil.CertificateRequestBlockType {
		return false
	}
	req, err := x509.ParseCertificateRequest(block.Bytes)
	if err != nil {
		return false
	}
	key, ok := req.PublicKey.(*ecdsa.PublicKey)
	if !ok || key.Curve != elliptic.P256() || req.SignatureAlgorithm != x509.ECDSAWithSHA256 || req.CheckSignature() != nil {
		return false
	}
	expected, err := certutil.MakeCSRFromTemplate(originalSignature{req}, profile)
	return err == nil && bytes.Equal(expected, spec.Request)
}

type approver struct {
	nodes        inventory
	registry     *registry
	role, digest string
	roles        rest.Interface
	requests     rest.Interface
}

func (a approver) reconcile(csr *cert.CertificateSigningRequest) error {
	if csr.DeletionTimestamp != nil || csr.UID == "" || csr.ResourceVersion == "" ||
		len(csr.Status.Conditions) != 0 || len(csr.Status.Certificate) != 0 {
		return nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	spec := csr.Spec
	if profile := a.nodes[spec.Username]; profile != nil {
		if spec.SignerName != cert.KubeletServingSignerName || !slices.Contains(spec.Groups, "system:nodes") ||
			!matches(spec, profile, cert.UsageServerAuth) {
			return nil
		}
		if a.registry != nil {
			if err := a.registry.checkStatic(ctx, profile); err != nil {
				return err
			}
		}
	} else if a.registry != nil {
		if ok, err := a.registry.allows(ctx, csr); err != nil || !ok {
			return err
		}
	} else {
		return nil
	}

	// The resource writer publishes one inventory digest for all replicas.
	// Never sleep and retry the role read with a stale enrollment record.
	var role rbacv1.ClusterRole
	if err := a.roles.Get().Resource("clusterroles").Name(a.role).MaxRetries(0).Do(ctx).Into(&role); err != nil {
		return err
	}
	if role.DeletionTimestamp != nil || role.Annotations["idr-inventory-sha256"] != a.digest {
		return fmt.Errorf("waiting for matching inventory on ClusterRole %s", a.role)
	}
	// Retain the inspected UID and resourceVersion. A concurrent approval,
	// denial or recreation under the same name must conflict.
	update := csr.DeepCopy()
	update.Status.Conditions = []cert.CertificateSigningRequestCondition{{
		Type:    cert.CertificateApproved,
		Status:  "True",
		Reason:  "DeclaredWorker",
		Message: "CSR matches the authorized worker identity and certificate profile",
	}}
	// UpdateApproval retries Retry-After responses internally. Only the queue
	// may retry, so every attempt reads the live inventory again.
	err := a.requests.Put().UseProtobufAsDefault().
		Resource("certificatesigningrequests").Name(csr.Name).SubResource("approval").
		Body(update).MaxRetries(0).Do(ctx).Error()
	if err != nil {
		return err
	}
	log.Printf("approved %s CSR %s for %s", spec.SignerName, csr.Name, spec.Username)
	return nil
}

func main() {
	if len(os.Args) != 2 && len(os.Args) != 4 {
		log.Fatal("usage: idr-kubelet-serving-approver INVENTORY [KUBECONFIG CLUSTERROLE]")
	}
	data, err := os.ReadFile(os.Args[1])
	if err != nil {
		log.Fatal(err)
	}
	var policy struct {
		Nodes      json.RawMessage
		Enrollment *authority
	}
	if err := json.Unmarshal(data, &policy); err != nil {
		log.Fatal(err)
	}
	reserved := map[string]string{}
	nodes, err := profiles(policy.Nodes, reserved)
	if err != nil {
		log.Fatal(err)
	}
	if len(os.Args) == 2 {
		return
	}
	config, err := clientcmd.BuildConfigFromFlags("", os.Args[2])
	if err != nil {
		log.Fatal(err)
	}
	// Each request costs up to seven reads, and workers that start together
	// discard an HTTPS request after 45 seconds.
	config.QPS, config.Burst = 50, 100
	client, err := certificates.NewForConfig(config)
	if err != nil {
		log.Fatal(err)
	}
	roles, err := rbac.NewForConfig(config)
	if err != nil {
		log.Fatal(err)
	}
	a := approver{
		nodes:    nodes,
		role:     os.Args[3],
		digest:   fmt.Sprintf("%x", sha256.Sum256(data)),
		roles:    roles.RESTClient(),
		requests: client.RESTClient(),
	}
	if policy.Enrollment != nil {
		api, err := core.NewForConfig(config)
		if err != nil {
			log.Fatal(err)
		}
		e := policy.Enrollment
		a.registry = &registry{
			reader:             idrenrollment.Registry{Maps: api.ConfigMaps(e.Namespace), Cluster: e.Cluster, ConfigMap: e.ConfigMap},
			bootstrapNamespace: e.BootstrapNamespace,
			api:                api,
			reserved:           reserved,
		}
		go a.watch(cert.KubeAPIServerClientKubeletSignerName)
	}
	a.watch(cert.KubeletServingSignerName)
}

func (a approver) watch(signer string) {
	selector := fields.OneTermEqualSelector("spec.signerName", signer)
	source := cache.NewListWatchFromClient(a.requests, "certificatesigningrequests", "", selector)
	informer := cache.NewSharedInformer(source, &cert.CertificateSigningRequest{}, 0)
	queue := workqueue.NewTypedDelayingQueue[string]()
	enqueue := func(obj any) { queue.Add(obj.(*cert.CertificateSigningRequest).Name) }
	_, err := informer.AddEventHandler(cache.ResourceEventHandlerFuncs{AddFunc: enqueue, UpdateFunc: func(_, obj any) { enqueue(obj) }})
	if err != nil {
		log.Fatal(err)
	}
	go informer.Run(nil)
	for {
		name, closed := queue.Get()
		if closed {
			return
		}
		obj, exists, err := informer.GetStore().GetByKey(name)
		if exists && err == nil {
			err = a.reconcile(obj.(*cert.CertificateSigningRequest))
		}
		if err != nil {
			log.Printf("CSR %s: %v", name, err)
			queue.AddAfter(name, 5*time.Second)
		}
		queue.Done(name)
	}
}
