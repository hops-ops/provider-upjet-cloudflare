package workers

import "github.com/crossplane/upjet/v2/pkg/config"

func Configure(p *config.Provider) {
	p.AddResourceConfigurator("cloudflare_workers_script", func(r *config.Resource) {
		r.References["bindings.service"] = config.Reference{TerraformName: "cloudflare_workers_script"}
	})
}

// placementDocs replaces descriptions that the generator would otherwise take
// from same-named fields elsewhere in the Script docs (the Durable Object
// migration mode, the rejected top-level region/hostname/host).
var placementDocs = map[string]string{
	"placement.mode":            `(String) Placement mode. "smart" enables Smart Placement. "targeted" runs the Worker near the one entry in target, which is then required. Available values: "smart", "targeted".`,
	"placement.target.region":   `(String) Cloud region in format 'provider:region', for example "aws:us-east-2".`,
	"placement.target.hostname": `(String) HTTP hostname for targeted placement.`,
	"placement.target.host":     `(String) TCP host:port for targeted placement.`,
	"placement.region":          `(String) Not supported: setting it fails validation. Use mode 'targeted' and target [{region: "aws:us-east-2"}] instead.`,
	"placement.hostname":        `(String) Not supported: setting it fails validation. Use mode 'targeted' and target [{hostname: "api.example.com"}] instead.`,
	"placement.host":            `(String) Not supported: setting it fails validation. Use mode 'targeted' and target [{host: "db.example.com:5432"}] instead.`,
}

// ConfigurePlacementDocs sets the Script placement field descriptions for
// both the cluster and namespaced Script.
func ConfigurePlacementDocs(p *config.Provider) {
	p.AddResourceConfigurator("cloudflare_workers_script", func(r *config.Resource) {
		for k, v := range placementDocs {
			r.MetaResource.ArgumentDocs[k] = v
		}
	})
}
