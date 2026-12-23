// Package mtlsgen adds an optional certificate chain source to the namespaced API.
package mtlsgen

import (
	"fmt"
	"go/format"
	"os"
	"path/filepath"
	"strings"
)

// ExtendCertificate runs after Upjet generates the certificate types.
// Upjet normally replaces a sensitive string with a selector. Keep its
// original inline API and add a second input only on namespaced Certificates.
// Extend the generated types before controller-gen derives the CRD and deepcopy.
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
		{"types", [][2]string{
			{"type CertificateParameters struct {", `type CertificateParameters struct {
    // CertificatesSecretRef selects a PEM chain from a Secret in this namespace.
    // +optional
    CertificatesSecretRef *v2.LocalSecretKeySelector ` + "`json:\"certificatesSecretRef,omitempty\" tf:\"-\"`"},
			{inline + `",message="spec.forProvider.certificates is a required parameter"`, inline + " || " + ref + `",message="provide certificates or certificatesSecretRef"
    // +kubebuilder:validation:XValidation:rule="!(` + ref + " && (" + inline + `))",message="certificatesSecretRef conflicts with inline certificates"`},
		}},
		{"terraformed", [][2]string{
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
		path := "zz_certificate_" + file.name + ".go"
		src, err := dir.ReadFile(path)
		if err != nil {
			return err
		}
		code := string(src)
		for _, edit := range file.edits {
			if strings.Count(code, edit[0]) != 1 {
				return fmt.Errorf("unexpected Upjet output in %s around %q", path, edit[0])
			}
			code = strings.Replace(code, edit[0], edit[1], 1)
		}
		out, err := format.Source([]byte(code))
		if err != nil {
			return err
		}
		if err := dir.WriteFile(path, out, 0600); err != nil {
			return err
		}
	}
	return nil
}
