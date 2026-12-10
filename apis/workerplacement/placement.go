// Package workerplacement turns a Worker Script's placement off when the spec
// stops declaring it.
package workerplacement

// ClearRemoved sends an empty placement while spec.forProvider declares none
// (absent or `{}`) and the Worker still reports a placement mode, and leaves
// placement out of the configuration once the Worker reports none.
//
// The Terraform provider treats placement as optional and computed: leaving it
// out of the configuration keeps the current value, so removing it from the
// spec would never turn placement off. An empty object uploads no placement,
// which turns it off. Sending the empty object only while a mode is observed
// keeps the plan empty afterwards: the provider reads an unplaced Worker back
// as no placement, which an empty object would differ from on every plan.
//
// An initProvider placement needs no exception: when Upjet uses initProvider,
// it merges it into this empty object and ignores later changes to its keys,
// so the init value is created once and then left alone.
func ClearRemoved(p map[string]any, observedMode *string) {
	if m, ok := p["placement"].(map[string]any); ok && len(m) == 0 {
		delete(p, "placement")
	}
	if _, ok := p["placement"]; ok || observedMode == nil {
		return
	}
	p["placement"] = map[string]any{}
}
