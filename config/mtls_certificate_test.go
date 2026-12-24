package config

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"

	"github.com/google/cel-go/cel"
	apiextensions "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	"sigs.k8s.io/yaml"

	"github.com/crossplane/crossplane-runtime/v2/pkg/feature"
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

func TestWorkerOptionalMTLSCertificateReference(t *testing.T) {
	scheme := runtime.NewScheme()
	if err := mtls.AddToScheme(scheme); err != nil {
		t.Fatal(err)
	}
	client := fake.NewClientBuilder().WithScheme(scheme).Build()
	script := &workers.Script{ObjectMeta: metav1.ObjectMeta{Namespace: "workers"}}
	optional, always := xpv2.ResolutionPolicyOptional, xpv2.ResolvePolicyAlways
	ref := &xpv2.NamespacedReference{Name: "client", Policy: &xpv2.Policy{Resolution: &optional, Resolve: &always}}
	previousID := "previous-id"
	script.Spec.ForProvider.Bindings = []workers.BindingsParameters{{CertificateIDRef: ref}}
	script.Spec.InitProvider.Bindings = []workers.BindingsInitParameters{{CertificateIDRef: ref.DeepCopy(), CertificateID: &previousID}}
	if err := script.ResolveReferences(t.Context(), client); err != nil {
		t.Fatal(err)
	}
	if fp, ip := script.Spec.ForProvider.Bindings[0], script.Spec.InitProvider.Bindings[0]; fp.CertificateIDRef == nil || ip.CertificateIDRef == nil || fp.CertificateID != nil || ip.CertificateID == nil || *ip.CertificateID != previousID {
		t.Fatal("an unavailable optional Certificate changed the reference or certificate ID")
	}
	certificate := &mtls.Certificate{ObjectMeta: metav1.ObjectMeta{Name: ref.Name, Namespace: script.Namespace}}
	meta.SetExternalName(certificate, "new-id")
	if err := client.Create(t.Context(), certificate); err != nil {
		t.Fatal(err)
	}
	if err := script.ResolveReferences(t.Context(), client); err != nil {
		t.Fatal(err)
	}
	if fp, ip := script.Spec.ForProvider.Bindings[0].CertificateID, script.Spec.InitProvider.Bindings[0].CertificateID; fp == nil || ip == nil || *fp != "new-id" || *ip != "new-id" {
		t.Fatal("binding did not resolve the Certificate after it became available")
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
	// Terraform can return the chain in state. Do not copy it back into
	// the inline field during late initialization or into observed status.
	if err := certificate.SetObservation(map[string]any{"certificates": "example-certificate", "id": "external-id"}); err != nil {
		t.Fatal(err)
	}
	if _, err := certificate.LateInitialize([]byte(`{"certificates":"example-certificate"}`)); err != nil {
		t.Fatal(err)
	}
	if certificate.GetID() != "external-id" {
		t.Fatal("lost certificate ID")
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

func TestMTLSCertificateInlineCompatibility(t *testing.T) {
	cfg := GetProviderNamespaced().Resources["cloudflare_mtls_certificate"]
	for _, tc := range []struct {
		name, manifest, want string
	}{
		{"inline", `{"forProvider":{"certificates":"inline"}}`, "inline"},
		{"init only", `{"forProvider":{},"initProvider":{"certificates":"initial"}}`, "initial"},
		{"inline overrides init", `{"forProvider":{"certificates":"inline"},"initProvider":{"certificates":"initial"}}`, "inline"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := &mtls.Certificate{ObjectMeta: metav1.ObjectMeta{Name: "client", Namespace: "certificates", UID: "client-uid"}}
			if err := json.Unmarshal([]byte(tc.manifest), &c.Spec); err != nil {
				t.Fatal(err)
			}
			flags := &feature.Flags{}
			flags.Enable(feature.EnableBetaManagementPolicies)
			producer, err := terraform.NewFileProducer(t.Context(), certificateSecrets{}, t.TempDir(), c, terraform.Setup{}, cfg, terraform.WithFileProducerFeatures(flags))
			if err != nil {
				t.Fatal(err)
			}
			params := producer.BuildMainTF()["resource"].(map[string]any)[cfg.Name].(map[string]any)[c.Name].(map[string]any)
			if params["certificates"] != tc.want {
				t.Fatal("inline chain did not reach Terraform")
			}
			if err := c.SetObservation(map[string]any{"certificates": tc.want}); err != nil {
				t.Fatal(err)
			}
			if got := c.Status.AtProvider.Certificates; got == nil || *got != tc.want {
				t.Fatal("existing observed chain was lost")
			}
		})
	}
}

// Evaluate the actual generated rules, including manifests that predate the selector.
func TestMTLSCertificateAdmission(t *testing.T) {
	raw, err := os.ReadFile("../package/crds/mtls.upjet-cloudflare.m.upbound.io_certificates.yaml")
	if err != nil {
		t.Fatal(err)
	}
	var crd apiextensions.CustomResourceDefinition
	if err := yaml.Unmarshal(raw, &crd); err != nil {
		t.Fatal(err)
	}
	env, err := cel.NewEnv(cel.Variable("self", cel.DynType))
	if err != nil {
		t.Fatal(err)
	}
	rules := crd.Spec.Versions[0].Schema.OpenAPIV3Schema.Properties["spec"].XValidations
	checks := make([]cel.Program, 0, len(rules))
	for _, rule := range rules {
		ast, issues := env.Compile(rule.Rule)
		if issues.Err() != nil {
			t.Fatal(issues.Err())
		}
		program, err := env.Program(ast)
		if err != nil {
			t.Fatal(err)
		}
		checks = append(checks, program)
	}
	for _, policy := range []string{"*", "Create", "Update", "Observe", "Delete"} {
		for _, tc := range []struct {
			inline, initial, secret, allowed bool
		}{
			{false, false, false, policy == "Observe" || policy == "Delete"},
			{true, false, false, true},
			{false, true, false, true},
			{true, true, false, true},
			{false, false, true, true},
			{true, false, true, false},
			{false, true, true, false},
			{true, true, true, false},
		} {
			fp := map[string]any{"accountId": "id", "ca": false}
			spec := map[string]any{"forProvider": fp, "managementPolicies": []string{policy}}
			if tc.inline {
				fp["certificates"] = "inline"
			}
			if tc.initial {
				spec["initProvider"] = map[string]any{"certificates": "init"}
			}
			if tc.secret {
				fp["certificatesSecretRef"] = map[string]any{"name": "client", "key": "tls.crt"}
			}
			allowed := true
			for _, check := range checks {
				result, _, err := check.Eval(map[string]any{"self": spec})
				if err != nil {
					t.Fatal(err)
				}
				allowed = allowed && result.Value() == true
			}
			if allowed != tc.allowed {
				t.Errorf("policy=%s case=%+v allowed=%t", policy, tc, allowed)
			}
		}
	}
}
