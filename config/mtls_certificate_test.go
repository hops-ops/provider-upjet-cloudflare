package config

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"github.com/crossplane/crossplane-runtime/v2/pkg/meta"
	xpv2 "github.com/crossplane/crossplane/apis/v2/core/v2"
	"github.com/crossplane/upjet/v2/pkg/terraform"
	mtls "github.com/wildbitca/provider-upjet-cloudflare/apis/namespaced/mtls/v1alpha1"
	workers "github.com/wildbitca/provider-upjet-cloudflare/apis/namespaced/workers/v1alpha1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
)

func TestWorkerMTLSCertificateReference(t *testing.T) {
	provider := GetProviderNamespaced()
	if got := provider.Resources["cloudflare_workers_script"].References["bindings.certificate_id"].TerraformName; got != "cloudflare_mtls_certificate" {
		t.Fatalf("certificate reference targets %q", got)
	}
	scheme := runtime.NewScheme()
	if err := mtls.AddToScheme(scheme); err != nil {
		t.Fatal(err)
	}
	certificate := &mtls.Certificate{ObjectMeta: metav1.ObjectMeta{
		Name: "client-certificate", Namespace: "certificates",
		Labels: map[string]string{"generation": "1"},
	}}
	meta.SetExternalName(certificate, "certificate-id")
	next := certificate.DeepCopy()
	next.Name = "next-certificate"
	next.Labels = map[string]string{"generation": "2"}
	meta.SetExternalName(next, "next-certificate-id")
	client := fake.NewClientBuilder().WithScheme(scheme).WithObjects(certificate, next).Build()
	script := &workers.Script{ObjectMeta: metav1.ObjectMeta{Namespace: "workers"}}
	always := xpv2.ResolvePolicyAlways
	script.Spec.ForProvider.Bindings = []workers.BindingsParameters{
		{CertificateIDRef: &xpv2.NamespacedReference{Name: certificate.Name, Namespace: certificate.Namespace, Policy: &xpv2.Policy{Resolve: &always}}},
		{CertificateIDSelector: &xpv2.NamespacedSelector{Namespace: certificate.Namespace, MatchLabels: certificate.Labels}},
	}
	if err := script.ResolveReferences(t.Context(), client); err != nil {
		t.Fatal(err)
	}
	for _, binding := range script.Spec.ForProvider.Bindings {
		if binding.CertificateID == nil || *binding.CertificateID != "certificate-id" {
			t.Fatal("binding did not resolve the external certificate ID")
		}
	}
	script.Spec.ForProvider.Bindings[0].CertificateIDRef.Name = next.Name
	if err := script.ResolveReferences(t.Context(), client); err != nil {
		t.Fatal(err)
	}
	if id := script.Spec.ForProvider.Bindings[0].CertificateID; id == nil || *id != "next-certificate-id" {
		t.Fatal("Resolve Always did not update the certificate ID")
	}
}

func TestWorkerWithoutMTLSProvider(t *testing.T) {
	// A Workers-only installation must still support literal certificate IDs
	// and unrelated binding types without querying a Certificate API.
	id := "literal-id"
	script := &workers.Script{}
	script.Spec.ForProvider.Bindings = []workers.BindingsParameters{{CertificateID: &id}, {}}
	client := fake.NewClientBuilder().WithScheme(runtime.NewScheme()).Build()
	if err := script.ResolveReferences(t.Context(), client); err != nil {
		t.Fatal(err)
	}
	if got := script.Spec.ForProvider.Bindings[0].CertificateID; got == nil || *got != id {
		t.Fatal("literal certificate ID was changed")
	}
}

type certificateSecrets struct{ noopSecrets }

func (certificateSecrets) GetSecretValue(_ context.Context, selector xpv2.SecretKeySelector) ([]byte, error) {
	if selector.Namespace != "certificates" || selector.Name != "client-tls" {
		return nil, fmt.Errorf("unexpected secret reference")
	}
	switch selector.Key {
	case "tls.crt":
		return []byte("example-certificate"), nil
	case "tls.key":
		return []byte("example-key"), nil
	default:
		return nil, fmt.Errorf("unexpected secret key")
	}
}

func TestMTLSCertificateSecretReferences(t *testing.T) {
	cfg := GetProviderNamespaced().Resources["cloudflare_mtls_certificate"]
	if !cfg.TerraformResource.Schema["certificates"].Sensitive {
		t.Fatal("certificate chain is not configured as sensitive")
	}
	certificate := &mtls.Certificate{ObjectMeta: metav1.ObjectMeta{
		Name: "client", Namespace: "certificates", UID: "client-uid",
	}}
	certificate.Spec.ForProvider.CertificatesSecretRef = &xpv2.LocalSecretKeySelector{
		LocalSecretReference: xpv2.LocalSecretReference{Name: "client-tls"},
		Key:                  "tls.crt",
	}
	certificate.Spec.ForProvider.PrivateKeySecretRef = &xpv2.LocalSecretKeySelector{
		LocalSecretReference: xpv2.LocalSecretReference{Name: "client-tls"},
		Key:                  "tls.key",
	}
	producer, err := terraform.NewFileProducer(t.Context(), certificateSecrets{}, t.TempDir(), certificate, terraform.Setup{}, cfg)
	if err != nil {
		t.Fatal(err)
	}
	parameters := producer.BuildMainTF()["resource"].(map[string]any)[cfg.Name].(map[string]any)[certificate.Name].(map[string]any)
	if parameters["certificates"] != "example-certificate" || parameters["private_key"] != "example-key" {
		t.Fatal("certificate and private key were not loaded from the Secret")
	}
	if parameters["lifecycle"].(map[string]any)["prevent_destroy"] != true {
		t.Fatal("certificate replacement must remain protected")
	}
	serialized, err := json.Marshal(certificate)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(serialized), "example-certificate") || strings.Contains(string(serialized), "example-key") {
		t.Fatal("Secret contents leaked into the Kubernetes object")
	}
	// An Observe-only Certificate can omit both references. No Secret lookup
	// should be attempted for the empty forProvider or initProvider.
	certificate.Spec.ForProvider.CertificatesSecretRef = nil
	certificate.Spec.ForProvider.PrivateKeySecretRef = nil
	certificate.SetManagementPolicies(xpv2.ManagementPolicies{xpv2.ManagementActionObserve})
	if _, err := terraform.NewFileProducer(t.Context(), certificateSecrets{}, t.TempDir(), certificate, terraform.Setup{}, cfg); err != nil {
		t.Fatal(err)
	}
}
