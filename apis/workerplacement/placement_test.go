package workerplacement

import (
	"reflect"
	"testing"
)

func TestClearRemoved(t *testing.T) {
	smart := "smart"
	cases := []struct {
		name     string
		params   map[string]any
		observed *string
		want     map[string]any
	}{
		{"declared mode is kept", map[string]any{"placement": map[string]any{"mode": "smart"}}, &smart, map[string]any{"placement": map[string]any{"mode": "smart"}}},
		{"removed while observed is turned off", map[string]any{}, &smart, map[string]any{"placement": map[string]any{}}},
		{"empty while observed is turned off", map[string]any{"placement": map[string]any{}}, &smart, map[string]any{"placement": map[string]any{}}},
		{"removed and not observed stays out", map[string]any{}, nil, map[string]any{}},
		{"empty and not observed is left out", map[string]any{"placement": map[string]any{}}, nil, map[string]any{}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ClearRemoved(tc.params, tc.observed)
			if !reflect.DeepEqual(tc.params, tc.want) {
				t.Fatalf("parameters = %v, want %v", tc.params, tc.want)
			}
		})
	}
}
