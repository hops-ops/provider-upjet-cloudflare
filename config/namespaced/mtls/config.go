package mtls

import ujconfig "github.com/crossplane/upjet/v2/pkg/config"

// Configure enables certificate chains to be read from Kubernetes Secrets.
func Configure(p *ujconfig.Provider) {
	p.AddResourceConfigurator("cloudflare_mtls_certificate", func(r *ujconfig.Resource) {
		certificates := r.TerraformResource.Schema["certificates"]
		certificates.Sensitive = true
		// Use a pointer for the Secret reference so an omitted initProvider
		// does not cause Upjet to look up an empty Secret name.
		certificates.Required = false
		certificates.Optional = true
		r.MarkAsRequired("certificates")
	})
}
