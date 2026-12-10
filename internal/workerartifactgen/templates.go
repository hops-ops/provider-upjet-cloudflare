// Package workerartifactgen extends Upjet templates for Worker uploads and
// for resource-specific late initialization Upjet cannot express.
// Keeping the extension here makes regeneration reproducible without patching Upjet.
package workerartifactgen

import (
	"fmt"
	"strings"

	"github.com/crossplane/upjet/v2/pkg/pipeline/templates"
)

const apiCondition = `and (eq .CRD.Kind "Script") (or (eq .CRD.Group "workers.upjet-cloudflare.upbound.io") (eq .CRD.Group "workers.upjet-cloudflare.m.upbound.io"))`
const tfCondition = `eq .Terraform.ResourceType "cloudflare_workers_script"`
const artifactImport = `workerartifact "github.com/wildbitca/provider-upjet-cloudflare/apis/workerartifact"`
const placementImport = `workerplacement "github.com/wildbitca/provider-upjet-cloudflare/apis/workerplacement"`

// Configure extends the templates at generation time, not the runtime provider.
func Configure() {
	controllerCondition := `eq .ResourceType "cloudflare_workers_script"`
	templates.ControllerTemplate = replace(templates.ControllerTemplate, "\t{{ .Imports }}", "\t{{ .Imports }}{{ if "+controllerCondition+" }}\n\tworkerartifactrefs \"github.com/wildbitca/provider-upjet-cloudflare/internal/workerartifact\"{{ end }}")
	templates.ControllerTemplate = replace(templates.ControllerTemplate, "\t\tmanaged.WithInitializers(initializers),", "\t\tmanaged.WithInitializers(initializers),{{ if "+controllerCondition+" }}\n\t\tmanaged.WithReferenceResolver(workerartifactrefs.NewReferenceResolver(mgr.GetClient())),{{ end }}")
	templates.CRDTypesTemplate = replace(templates.CRDTypesTemplate, "\t{{ .Imports }}", "\t{{ .Imports }}{{ if "+apiCondition+" }}\n\t"+artifactImport+"{{ end }}")
	templates.CRDTypesTemplate = replace(templates.CRDTypesTemplate, "\tForProvider       {{ .CRD.ForProviderType }} `json:\"forProvider\"`", `{{ if `+apiCondition+` }}
	// Artifact optionally selects a digest-pinned prebuilt Worker bundle.
	// +optional
	Artifact *workerartifact.Source `+"`json:\"artifact,omitempty\"`"+`
	// ArtifactFiles is disposable local state and is never written to Kubernetes.
	ArtifactFiles *workerartifact.Files `+"`json:\"-\"`"+`
{{ end }}	ForProvider       {{ .CRD.ForProviderType }} `+"`json:\"forProvider\"`")
	templates.CRDTypesTemplate = replace(templates.CRDTypesTemplate, "\tAtProvider          {{ .CRD.AtProviderType }} `json:\"atProvider,omitempty\"`", "\tAtProvider          {{ .CRD.AtProviderType }} `json:\"atProvider,omitempty\"`\n{{ if "+apiCondition+" }}\t// ResolvedArtifactDigest identifies the fetched bundle, not deployment health.\n\t// +optional\n\tResolvedArtifactDigest string `json:\"resolvedArtifactDigest,omitempty\"`\n{{ end }}")
	templates.TerraformedTemplate = replace(templates.TerraformedTemplate, "\t{{ .Imports }}", "\t{{ .Imports }}{{ if "+tfCondition+" }}\n\t"+artifactImport+"\n\t"+placementImport+"{{ end }}")
	anchor := `    return base, json.TFParser.Unmarshal(p, &base)
}

// SetParameters`
	replacement := `{{ if ` + tfCondition + ` }}
    if err := json.TFParser.Unmarshal(p, &base); err != nil { return nil, err }
    if tr.Spec.Artifact != nil && tr.GetDeletionTimestamp() == nil {
        if err := tr.ValidateWorkerArtifactInputs(); err != nil { return nil, err }
    }
    if tr.GetDeletionTimestamp() == nil {
        var observedMode *string
        if tr.Status.AtProvider.Placement != nil { observedMode = tr.Status.AtProvider.Placement.Mode }
        workerplacement.ClearRemoved(base, observedMode)
    }
    return workerartifact.Parameters(tr.Spec.Artifact, tr.Spec.ArtifactFiles, tr.GetDeletionTimestamp() != nil, "{{ .Terraform.ResourceType }}", base)
{{ else }}    return base, json.TFParser.Unmarshal(p, &base)
{{ end }}}

// SetParameters`
	templates.TerraformedTemplate = replace(templates.TerraformedTemplate, anchor, replacement)
	templates.TerraformedTemplate = replace(templates.TerraformedTemplate, "    li := resource.NewGenericLateInitializer(opts...)", `{{ if `+tfCondition+` }}
    // Placement is never copied back: removing it from the spec turns it off.
    opts = append(opts, resource.WithNameFilter("Placement"))
    if tr.Spec.Artifact != nil {
        for _, name := range []string{"Content", "ContentFile", "ContentSha256", "ContentType", "MainModule", "Modules", "Files", "BodyPart", "Assets", "KeepAssets"} {
            opts = append(opts, resource.WithNameFilter(name))
        }
    }
{{ end }}    li := resource.NewGenericLateInitializer(opts...)`)
	// Gateway settings.regions (a map of objects) is filtered from Upjet's
	// generic late initializer, which cannot copy such maps. It is optional
	// and not computed, so leaving it unset would plan the removal of the
	// live regions: copy the observed map when the spec has none.
	templates.TerraformedTemplate = replace(templates.TerraformedTemplate, "    return li.LateInitialize(&tr.Spec.ForProvider, params)", `{{ if eq .Terraform.ResourceType "cloudflare_zero_trust_gateway_settings" }}    changed, err := li.LateInitialize(&tr.Spec.ForProvider, params)
    if err != nil || params.Settings == nil || len(params.Settings.Regions) == 0 { return changed, err }
    if tr.Spec.ForProvider.Settings == nil { tr.Spec.ForProvider.Settings = &TrustGatewaySettingsSettingsParameters{} }
    if tr.Spec.ForProvider.Settings.Regions != nil { return changed, nil }
    tr.Spec.ForProvider.Settings.Regions = make(map[string]RegionsParameters, len(params.Settings.Regions))
    for k, v := range params.Settings.Regions { tr.Spec.ForProvider.Settings.Regions[k] = *v.DeepCopy() }
    return true, nil{{ else }}    return li.LateInitialize(&tr.Spec.ForProvider, params){{ end }}`)
	templates.TerraformedTemplate += `
{{ if ` + tfCondition + ` }}
// GetWorkerArtifact returns the optional immutable bundle selection.
func (tr *{{ .CRD.Kind }}) GetWorkerArtifact() *workerartifact.Source { return tr.Spec.Artifact }
// GetWorkerArtifactFiles returns the controller-local bundle attachment.
func (tr *{{ .CRD.Kind }}) GetWorkerArtifactFiles() *workerartifact.Files { return tr.Spec.ArtifactFiles }
// SetWorkerArtifactFiles attaches controller-local files without persisting paths.
func (tr *{{ .CRD.Kind }}) SetWorkerArtifactFiles(files *workerartifact.Files) { tr.Spec.ArtifactFiles = files }
// SetResolvedWorkerArtifact records which immutable bundle was fetched.
func (tr *{{ .CRD.Kind }}) SetResolvedWorkerArtifact(digest string) { tr.Status.ResolvedArtifactDigest = digest }
// ValidateWorkerArtifactInputs rejects conflicting code and asset input owners.
func (tr *{{ .CRD.Kind }}) ValidateWorkerArtifactInputs() error {
    if err := workerartifact.ValidateRawInputs(tr.Spec.ForProvider); err != nil { return err }
    return workerartifact.ValidateRawInputs(tr.Spec.InitProvider)
}
{{ end }}`
}

func replace(template, anchor, replacement string) string {
	if strings.Count(template, anchor) != 1 {
		panic(fmt.Sprintf("Worker artifact template extension expected one anchor %q", anchor))
	}
	return strings.Replace(template, anchor, replacement, 1)
}
