package main

import (
	"strings"
	"testing"
)

func TestSuiteNameComponentErr(t *testing.T) {
	testCases := []struct {
		name  string
		field string
		value string
	}{
		{name: "plain product id passes", field: "product id", value: "acm"},
		{name: "path-like tag value passes", field: "tag value", value: "policy-set/opp-bundle/deployment"},
		{name: "separator in product id", field: "product id", value: "ac//m"},
		{name: "separator in preset suite name", field: "preset suite name", value: "policy//smoke"},
		{name: "separator in tag key", field: "tag key", value: "Test//Group"},
		{name: "separator in tag value", field: "tag value", value: "a//b"},
		{name: "separator in label", field: "label", value: "RunEnv//OPP"},
	}

	for _, tc := range testCases {
		t.Run(tc.name, func(t *testing.T) {
			err := suiteNameComponentErr(tc.field, tc.value)
			if !strings.Contains(tc.value, "//") {
				if err != nil {
					t.Fatalf("unexpected error: %v", err)
				}
				return
			}
			if err == nil {
				t.Fatal("expected an error naming the field and value, got nil")
			}
			if got := err.Error(); !strings.Contains(got, tc.field) || !strings.Contains(got, tc.value) {
				t.Fatalf("error %q does not identify field %q and value %q", got, tc.field, tc.value)
			}
		})
	}
}
