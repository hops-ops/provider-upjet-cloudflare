// Package mtlsgen extends the generated namespaced mTLS API and Worker bindings.
package mtlsgen

import (
	"fmt"
	"go/format"
	"os"
	"path/filepath"
	"strings"
)

// ExtendCertificate runs after Upjet and before controller-gen derives the CRD and deepcopy.
// Keep the inline chain API alongside the optional Secret source on Certificates.
func ExtendCertificate(root string) error {
	dir, err := os.OpenRoot(filepath.Join(root, "apis", "namespaced", "mtls", "v1alpha1"))
	if err != nil {
		return err
	}
	defer func() { _ = dir.Close() }()
	const inline = "has(self.forProvider.certificates) || (has(self.initProvider) && has(self.initProvider.certificates))"
	const ref = "has(self.forProvider.certificatesSecretRef)"
	for _, file := range []struct {
		name  string
		edits [][2]string
	}{
		{"zz_certificate_types.go", [][2]string{
			{"type CertificateParameters struct {", `type CertificateParameters struct {
    // CertificatesSecretRef selects a PEM chain from a Secret in this namespace.
    // +optional
    CertificatesSecretRef *v2.LocalSecretKeySelector ` + "`json:\"certificatesSecretRef,omitempty\" tf:\"-\"`"},
			{inline + `",message="spec.forProvider.certificates is a required parameter"`, inline + " || " + ref + `",message="provide certificates or certificatesSecretRef"
    // +kubebuilder:validation:XValidation:rule="!(` + ref + " && (" + inline + `))",message="certificatesSecretRef conflicts with inline certificates"`},
		}},
		{"zz_certificate_terraformed.go", [][2]string{
			{`return map[string]string{"private_key": "privateKeySecretRef"}`, `if tr.Spec.ForProvider.CertificatesSecretRef != nil {
      return map[string]string{"private_key": "privateKeySecretRef", "certificates": "certificatesSecretRef"}
    }
    return map[string]string{"private_key": "privateKeySecretRef"}`},
			{"return json.TFParser.Unmarshal(p, &tr.Status.AtProvider)", `if err := json.TFParser.Unmarshal(p, &tr.Status.AtProvider); err != nil { return err }
    if tr.Spec.ForProvider.CertificatesSecretRef != nil {
        tr.Status.AtProvider.Certificates = nil
    }
    return nil`},
			{"return li.LateInitialize(&tr.Spec.ForProvider, params)", `if tr.Spec.ForProvider.CertificatesSecretRef != nil {
        params.Certificates = nil
    }
    return li.LateInitialize(&tr.Spec.ForProvider, params)`},
		}},
	} {
		if err := rewrite(dir, file.name, file.edits); err != nil {
			return err
		}
	}
	return nil
}

// ExtendWorkerReferences runs after angryjet generates the final resolver.
func ExtendWorkerReferences(root string) error {
	dir, err := os.OpenRoot(filepath.Join(root, "apis", "namespaced", "workers", "v1alpha1"))
	if err != nil {
		return err
	}
	defer func() { _ = dir.Close() }()
	return rewrite(dir, "zz_generated.resolvers.go", [][2]string{
		preserveOptionalBinding("ForProvider"),
		preserveOptionalBinding("InitProvider"),
	})
}

func rewrite(dir *os.Root, name string, edits [][2]string) error {
	src, err := dir.ReadFile(name)
	if err != nil {
		return err
	}
	code := string(src)
	for _, edit := range edits {
		if strings.Count(code, edit[0]) != 1 {
			return fmt.Errorf("unexpected generator output in %s around %q", name, edit[0])
		}
		code = strings.Replace(code, edit[0], edit[1], 1)
	}
	out, err := format.Source([]byte(code))
	if err != nil {
		return err
	}
	return dir.WriteFile(name, out, 0600)
}

func preserveOptionalBinding(provider string) [2]string {
	assignment := "mg.Spec." + provider + ".Bindings[i3].CertificateID = reference.ToPtrValue(rsp.ResolvedValue)"
	return [2]string{assignment, `// Optional resolution can return no value while the Certificate is unavailable.
        if rsp.ResolvedValue == "" {
            continue
        }
        ` + assignment}
}
