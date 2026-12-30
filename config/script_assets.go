package config

import ujconfig "github.com/crossplane/upjet/v2/pkg/config"

func configureScriptAssets(p *ujconfig.Provider) {
	p.AddResourceConfigurator("cloudflare_workers_script", func(r *ujconfig.Resource) {
		// Normalize both spec and observation before Upjet's dynamic conversion
		// computes the Terraform type for run_worker_first.
		r.TerraformConversions = append([]ujconfig.TerraformConversion{scriptAssetsConversion{}}, r.TerraformConversions...)
	})
}

// scriptAssetsConversion keeps the dynamic run_worker_first value in Kubernetes
// as a plain boolean or list of paths. Terraform may return a type/value
// envelope in state, while Upjet expects the plain value from the managed
// resource when restoring state. Normalize in both directions so a refresh
// can also recover objects that already contain nested envelopes.
// Do not modify other dynamic attributes or any unrelated asset settings.
type scriptAssetsConversion struct{}

func (scriptAssetsConversion) Convert(params map[string]any, _ *ujconfig.Resource, _ ujconfig.Mode) (map[string]any, error) {
	assets, ok := params["assets"].(map[string]any)
	if !ok {
		return params, nil
	}
	configuration, ok := assets["config"].(map[string]any)
	if !ok {
		return params, nil
	}
	value, present := configuration["run_worker_first"]
	if !present {
		return params, nil
	}
	for {
		envelope, ok := value.(map[string]any)
		if !ok || len(envelope) != 2 {
			break
		}
		typeDescriptor, hasType := envelope["type"]
		inner, hasValue := envelope["value"]
		if !hasType || !hasValue {
			break
		}
		switch typeDescriptor.(type) {
		case string, []any:
			value = inner
		default:
			return params, nil
		}
	}
	configuration["run_worker_first"] = value
	return params, nil
}
