package config

import (
	"encoding/json"
	"reflect"
	"testing"

	ujconfig "github.com/crossplane/upjet/v2/pkg/config"
	"github.com/hashicorp/terraform-plugin-go/tfprotov6"
	"github.com/hashicorp/terraform-plugin-go/tftypes"
)

func TestScriptAssetsRunWorkerFirstDynamicState(t *testing.T) {
	cases := []struct {
		name  string
		value string
		want  any
	}{
		{"true", `true`, true},
		{"false", `false`, false},
		{"paths", `["/api/*","!/assets/*"]`, []any{"/api/*", "!/assets/*"}},
		{"legacy boolean", `{"type":"bool","value":true}`, true},
		{"legacy nested boolean", `{"type":["object",{"type":"string","value":"bool"}],"value":{"type":"bool","value":true}}`, true},
		{"legacy path list", `{"type":["list","string"],"value":["/api/*","!/assets/*"]}`, []any{"/api/*", "!/assets/*"}},
	}
	providers := map[string]func() *ujconfig.Provider{"cluster": GetProvider, "namespaced": GetProviderNamespaced}
	for scope, provider := range providers {
		t.Run(scope, func(t *testing.T) {
			resource := provider().Resources["cloudflare_workers_script"]
			for _, tc := range cases {
				t.Run(tc.name, func(t *testing.T) {
					var params map[string]any
					if err := json.Unmarshal([]byte(`{"assets":{"config":{"run_worker_first":`+tc.value+`,"html_handling":"auto-trailing-slash"}}}`), &params); err != nil {
						t.Fatal(err)
					}
					observation, err := resource.ApplyTFConversions(params, ujconfig.FromTerraform)
					if err != nil {
						t.Fatal(err)
					}
					config := observation["assets"].(map[string]any)["config"].(map[string]any)
					if !reflect.DeepEqual(config["run_worker_first"], tc.want) || config["html_handling"] != "auto-trailing-slash" {
						t.Fatalf("unexpected observation: %#v", config)
					}
					// Rebuild Terraform state directly from an existing status,
					// including the malformed nested shape seen in production-like staging.
					if err := json.Unmarshal([]byte(`{"assets":{"config":{"run_worker_first":`+tc.value+`}}}`), &params); err != nil {
						t.Fatal(err)
					}
					state, err := resource.ApplyTFConversions(params, ujconfig.ToTerraform)
					if err != nil {
						t.Fatal(err)
					}
					value := state["assets"].(map[string]any)["config"].(map[string]any)["run_worker_first"]
					raw, err := json.Marshal(value)
					if err != nil {
						t.Fatal(err)
					}
					if _, err := (tfprotov6.DynamicValue{JSON: raw}).Unmarshal(tftypes.DynamicPseudoType); err != nil {
						t.Fatalf("could not decode restored Terraform value %s: %v", raw, err)
					}
					serializedState, err := json.Marshal(state)
					if err != nil {
						t.Fatal(err)
					}
					var restored map[string]any
					if err := json.Unmarshal(serializedState, &restored); err != nil {
						t.Fatal(err)
					}
					recovered, err := resource.ApplyTFConversions(restored, ujconfig.FromTerraform)
					if err != nil {
						t.Fatal(err)
					}
					got := recovered["assets"].(map[string]any)["config"].(map[string]any)["run_worker_first"]
					if !reflect.DeepEqual(got, tc.want) {
						t.Fatalf("got %#v, want %#v", got, tc.want)
					}
				})
			}
		})
	}
}
