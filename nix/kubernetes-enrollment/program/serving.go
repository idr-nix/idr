package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"slices"
	"time"

	cert "k8s.io/api/certificates/v1"
	meta "k8s.io/apimachinery/pkg/apis/meta/v1"
	certificates "k8s.io/client-go/kubernetes/typed/certificates/v1"
	"k8s.io/client-go/rest"
	certutil "k8s.io/client-go/util/cert"
)

type endpoint struct {
	Server, CAFile, TLSServerName string
}

// Kubelet includes its transport IPs even with AllowDNSOnlyNodeCSR.
// Only management DNS is authorized for these workers.
func (c client) serveCert(ctx context.Context, name, token string) error {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return err
	}
	subject := pkix.Name{CommonName: "system:node:" + name, Organization: []string{"system:nodes"}}
	csr, err := certutil.MakeCSRFromTemplate(key, &x509.CertificateRequest{Subject: subject, DNSNames: []string{name}})
	if err != nil {
		return err
	}
	api, err := certificates.NewForConfig(&rest.Config{Host: c.API.Server, BearerToken: token, TLSClientConfig: rest.TLSClientConfig{CAFile: c.API.CAFile, ServerName: c.API.TLSServerName}})
	if err != nil {
		return err
	}
	requests := api.CertificateSigningRequests()
	obj, err := requests.Create(ctx, &cert.CertificateSigningRequest{
		ObjectMeta: meta.ObjectMeta{GenerateName: "idr-serving-"},
		Spec:       cert.CertificateSigningRequestSpec{Request: csr, SignerName: cert.KubeletServingSignerName, Usages: []cert.KeyUsage{cert.UsageDigitalSignature, cert.UsageServerAuth}},
	}, meta.CreateOptions{})
	if err != nil {
		return err
	}
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Second):
		}
		current, err := requests.Get(ctx, obj.Name, meta.GetOptions{})
		if err != nil {
			return err
		}
		if current.UID != obj.UID || current.DeletionTimestamp != nil {
			return conflict
		}
		for _, condition := range current.Status.Conditions {
			if condition.Type == cert.CertificateDenied || condition.Type == cert.CertificateFailed {
				return errors.New("serving request denied or failed")
			}
		}
		if len(current.Status.Certificate) == 0 {
			continue
		}
		der, err := x509.MarshalECPrivateKey(key)
		if err != nil {
			return err
		}
		pair := append(current.Status.Certificate, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der})...)
		if _, err := servingLeaf(pair, name); err != nil {
			return err
		}
		return c.publishKubelet(c.State+"/serving/pair.pem", pair)
	}
}

func servingLeaf(pair []byte, name string) (*x509.Certificate, error) {
	tlsPair, err := tls.X509KeyPair(pair, pair)
	if err != nil {
		return nil, err
	}
	leaf, err := x509.ParseCertificate(tlsPair.Certificate[0])
	if err != nil {
		return nil, err
	}
	if leaf.Subject.CommonName != "system:node:"+name || !slices.Equal(leaf.Subject.Organization, []string{"system:nodes"}) || !slices.Equal(leaf.DNSNames, []string{name}) || len(leaf.IPAddresses)+len(leaf.EmailAddresses)+len(leaf.URIs) != 0 || leaf.IsCA || !slices.Equal(leaf.ExtKeyUsage, []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}) {
		return nil, errors.New("unexpected serving leaf")
	}
	return leaf, nil
}
